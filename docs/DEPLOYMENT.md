# Deployment Runbook

**كل هذا يُنفّذ من جهازك — لا GitHub ولا CI مطلوب.**
للتفاصيل الكاملة: `docs/LOCAL_BUILD.md`.

Order matters: Supabase → secrets → Worker → portal → app.

---

## 0. Prerequisites

- Apple Developer Program membership (Ad Hoc requires the paid tier).
- A Cloudflare account with a zone you control (`yourdomain.com`).
- A Supabase project (Postgres + Storage).
- Node 22, Wrangler 4, Xcode 16.2, XcodeGen.

## 1. Supabase

1. Create the project, then run `supabase/schema.sql` in the SQL editor.
2. Create your admin user: **Authentication → Users → Add user**.
3. Promote it:
   ```sql
   insert into public.admin_users (user_id, email)
   select id, email from auth.users where email = 'you@yourdomain.com';
   ```
4. Confirm RLS is live — this must return 0 rows with the anon key:
   ```sql
   select * from public.sources;   -- as anon
   ```
5. Copy from **Project Settings → API**: `Project URL` and `service_role` key.
   The service-role key goes to the Worker only. Never to the app.

## 2. Secrets

Generate the cryptographic material once, store it in GitHub Secrets:

```bash
openssl rand -base64 32     # ENCRYPTION_KEY     (must decode to 32 bytes)
openssl rand -base64 48     # MANIFEST_HMAC_KEY
openssl rand -hex 32        # ADMIN_API_KEY
openssl rand -hex 16        # INVITE_CODE
```

| Secret | Used for | Rotation |
|---|---|---|
| `SUPABASE_URL` | Worker → Postgres | n/a |
| `SUPABASE_SERVICE_ROLE_KEY` | Worker → Postgres/Storage | quarterly |
| `ENCRYPTION_KEY` | Sealing `.p12` / profile / password | **rotating invalidates stored material** — re-upload certs |
| `MANIFEST_HMAC_KEY` | Manifest + asset tokens | any time; tokens just expire |
| `ADMIN_API_KEY` | Admin routes + in-app admin unlock | quarterly |
| `INVITE_CODE` | Device self-enrolment | per onboarding batch |
| `CLOUDFLARE_API_TOKEN` | Deploy | scoped: Workers Scripts:Edit only |
| `CLOUDFLARE_ACCOUNT_ID` | Deploy | n/a |

`scripts/deploy-edge.sh` (و`deploy-worker.yml` إن استخدمت CI) يرفض النشر إذا لم
يفكّ `ENCRYPTION_KEY` إلى 32 بايت بالضبط.

## 3. Cloudflare Worker

1. Edit `worker/wrangler.toml` — replace `yourdomain.com`.
2. Add the `api` DNS record (proxied) if it does not exist.
3. انشر بأمر واحد:
   ```bash
   ./scripts/deploy-edge.sh
   ```
4. Verify:
   ```bash
   curl -s https://api.yourdomain.com/healthz
   curl -s -o /dev/null -w '%{http_code}\n' https://api.yourdomain.com/v1/catalog   # expect 403
   ```

## 4. Web portal

Host `web/index.html` on Cloudflare Pages (or the same zone). Update:

- `CONFIG.API_BASE` → your Worker host
- `CONFIG.SUPPORT_URL` → your support address

The portal is static: no build step, no external assets, inline CSS/SVG only.

## 5. Provisioning certificates (`docs/PROVISIONING.md`)

You need, **per certificate batch**:

1. An Ad Hoc distribution certificate (`.p12` + password) from the portal.
2. A `.mobileprovision` whose `ProvisionedDevices` includes every target UDID.

Apple's portal has no API for Ad Hoc profile generation, so the practical
workflow is a Mac (or `fastlane sigh` with `adhoc`) that regenerates the profile
whenever the device list changes. See `PROVISIONING.md`.

## 6. iOS build

```bash
./ios/scripts/bootstrap-zsign.sh
cd ios && xcodegen generate && open PlusStore.xcodeproj
```

```bash
./scripts/build-local.sh
```

الناتج `build/PlusStore.ipa` **غير قابل للتثبيت كما هو** — إنه الحمولة التي
يوقّعها التطبيق على الجهاز. لتثبيت مباشر للتجربة:
`./scripts/build-local.sh --sign` (انظر `LOCAL_BUILD.md`).

## 7. First end-to-end test

1. Admin adds a subscriber (UDID + name) in the dashboard.
2. Admin uploads `.p12` + `.mobileprovision` + password for that device.
3. Admin taps **نسخ رابط التفعيل** and sends it to the device.
4. Device opens the link → portal verifies → `plusstore://auth?token=…` → app.
5. Admin grants the app entitlement from the dashboard.
6. Device taps Install → watch the five stages in the progress sheet.

If step 6 stalls at «فتح مثبّت النظام», that is the loopback-origin constraint
described in `ARCHITECTURE.md §7`. Report which iOS version, and use the
export fallback in the meantime.

## 8. Routine operations

| Task | Cadence |
|---|---|
| Renew Ad Hoc certs before expiry | every 11 months |
| Review `audit_log` for anomalies | weekly |
| Rotate `ADMIN_API_KEY` | quarterly |
| Prune device list before membership renewal | annually |
| Confirm `signing_material.expires_at` never precedes `devices.expires_at` | on every upload |
