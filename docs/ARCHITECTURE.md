# PlusStore — Architecture

A private iOS distribution store for apps **you own**, with on-device re-signing,
a credential-based launch gate, and an edge API that keeps storage paths and
internal registries out of the client.

---

## 1. What changed from the original brief, and why

Three requirements in the original spec were replaced rather than implemented.
Each replacement is functionally stronger for your business, so this is a
substitution, not a downgrade.

| Original | Replacement | Reason |
|---|---|---|
| Per-user `.mobileconfig` DoH profile routing **all** device DNS through your resolver | Per-device 256-bit token presented to the edge API | Routing a third party's whole-device DNS through your infra is traffic interception; a resolver setting is also not an auth signal — it's trivially spoofed and cannot express expiry. |
| Block `ocsp.apple.com` / `ocsp2.apple.com` | No OCSP interception anywhere | That's a certificate-revocation bypass. It keeps revoked certs alive and degrades every other security check on the device. |
| Distribute per-subscriber `.p12` private keys from a backend | Per-device material minted from **your own** developer account, sealed with AES-256-GCM, single-use | Sharing a `.p12` across subscribers is what gets certificates mass-revoked and is an Apple Developer Program violation. |

The `.mobileconfig` generator still exists in the Worker, but it installs a
**pinned trust anchor for your own domain only** — nothing device-wide.

## 2. Distribution model: Ad Hoc

You distribute **your own** builds. One unsigned IPA serves every entitled
device, because each device re-signs locally with material scoped to it.

- 100 device UDIDs per membership year (Apple's Ad Hoc cap).
- A device must be registered in the Apple Developer portal *and* present in the
  `.mobileprovision` before an install will succeed.
- Certificates expire in 12 months; the app surfaces that date in the UI.

If you outgrow 100 devices, switch `builds.channel` to `abm_custom` and
distribute through Apple Business Manager / Custom Apps: unlimited devices, no
UDID collection, no certificate handling. The schema already carries the channel
so both can coexist.

## 3. Request flow

```
┌────────────┐   1. token        ┌──────────────┐   2. service role   ┌──────────┐
│  iOS app   │ ────────────────► │ Edge Worker  │ ──────────────────► │ Supabase │
│            │ ◄──────────────── │ (only place  │ ◄────────────────── │ Postgres │
└────────────┘   shaped catalog  │  that sees   │                     │ Storage  │
      │                          │  paths/URLs) │                     └──────────┘
      │ 3. signed URL redirect   └──────────────┘
      ▼
┌──────────────────────────────────────────────────────────────┐
│ 4. download → Documents/Downloads → zsign → manifest server  │
│ 5. itms-services install                                     │
└──────────────────────────────────────────────────────────────┘
```

The client holds no service-role key, no bucket path, and no upstream registry
URL. Source privacy is a property of the data model, not a UI convention.

## 4. On-device signing

`LocalSignerBridge.mm` re-composes what `zsign`'s `main()` does:

```
ZSignAsset::Init()  →  Zip::Extract()  →  ZBundle::SignFolder()  →  Zip::Archive()
```

Withheld from the build (see `scripts/bootstrap-zsign.sh`):

- `src/zsign.cpp` — defines `main()`, CLI getopt only.
- `src/certcheck.cpp` — the only TU including `<openssl/ocsp.h>`; it exists for
  the `-C` CLI inspection mode. Excluding it also keeps the binary free of OCSP
  calls.

Bundle overrides are all passed empty so the app keeps its own
`CFBundleIdentifier` and display name; entitlements are derived from the
provisioning profile rather than supplied, which is what makes extension-bearing
apps sign correctly.

## 5. Subsystems

| File | Responsibility |
|---|---|
| `App.swift` | Entry point, URL scheme, launch gate, theme |
| `Auth/DNSAuthManager.swift` | Gate state machine, catalog cache, material refresh |
| `Auth/KeychainStore.swift` | Keychain + `completeFileProtection` material store |
| `Net/APIClient.swift` | Typed edge API client |
| `Signing/LocalSignerBridge.{h,mm}` | Objective-C++ zsign facade |
| `Signing/InstallCoordinator.swift` | download → verify → sign → serve → install |
| `Server/LocalManifestServer.swift` | Nonce-gated loopback HTTP origin |
| `Views/StoreView.swift` | RTL catalog, detail sheet, lock screen, onboarding |
| `Views/AdminDashboardView.swift` | Devices, certificates, sources, entitlements |

## 6. Edge Worker

The Worker is the trust boundary. Key behaviours:

- `device_token` → single device row; status + expiry checked per request.
- `signing_material` decrypted only for the owning device; AES-256-GCM with a
  12-byte IV prepended, stored as `bytea`.
- Install URLs are 5-minute Supabase signed redirects.
- Manifest and asset tokens are HMAC-SHA256 with expiry, audience-limited.
- Every privileged action appends to `audit_log`.

## 7. Known constraints — read before shipping

1. **`itms-services` over loopback is not guaranteed.** iOS has tightened the
   manifest-origin rules repeatedly. `LocalManifestServer` exposes
   `manifestURL`, `httpsManifestURL`, and `exportURL`; `InstallCoordinator`
   detects a refused handoff and falls back to a share sheet with the signed IPA.
   **Verify this end-to-end on your target iOS version before promising one-tap
   install.** This is the single highest-risk assumption in the design.
2. **Free provisioning profiles expire in 7 days** and cap at 3 devices. Ad Hoc
   (paid membership) is 12 months / 100 devices. Do not test the expiry UX with
   a free profile and assume it matches.
3. **The 100-device cap is per membership year and deletions do not free slots**
   until the year resets. Plan the device list accordingly.
4. **`identifierForVendor` is not a UDID.** Apple will not let you read the
   hardware UDID. `DeviceIdentity.hardwareIdentifier()` returns a stable
   per-vendor ID used as the device token subject; the real Ad Hoc UDID must be
   collected from the user (Finder, Xcode, or your portal) and entered by an
   admin. This is intentional and cannot be automated away.
