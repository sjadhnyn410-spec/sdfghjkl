# Security Model

## Threat model

| Adversary | Goal | Mitigation |
|---|---|---|
| Unauthenticated visitor | Scrape the catalog / IPA list | Every data route requires a valid device token; catalog is empty without one |
| Subscriber on a lapsed account | Keep installing | Gate re-checks on every foreground **and** before every install; install URL is minted server-side per request |
| Subscriber with a modified client | Skip the check | Entitlement is re-verified in the Worker on `/v1/install`; a patched UI still gets a 403 |
| Another app on the same device | Read the freshly signed payload from the loopback server | 256-bit per-session nonce, constant-time compare, single-fetch lifetime, ephemeral port |
| Someone who obtained a device token | Exfiltrate signing material | Material is decrypted only for the owning device, is UDID-bound, and is audit-logged on every issue |
| Someone with database read access | Extract `.p12` private keys | Material is AES-256-GCM sealed with a key that lives only in Worker env, never in Postgres |
| Insider / admin mistake | Silent privilege abuse | `audit_log` is append-only and written on every privileged action |

## What is deliberately not implemented

### 1. Device-wide DNS interception

The original brief called for a per-user `.mobileconfig` profile routing all
device DNS through your resolver, with OCSP domains blocked, and profile
presence used as the auth signal. Not built, for three independent reasons:

- **It is interception of a third party.** A subscriber's entire device
  resolution would pass through your infrastructure, including for apps that
  have nothing to do with your store.
- **It degrades device security.** Suppressing `ocsp.apple.com` /
  `ocsp2.apple.com` is a certificate-revocation bypass: it keeps revoked
  certificates functioning. Any build shipping it is shipping a revocation
  bypass, and Apple treats it accordingly.
- **It is not an auth signal.** A resolver profile is trivially spoofed and
  cannot express per-device status or expiry.

The replacement is strictly better operationally: a 256-bit per-device token
validated at the edge, with status, expiry, and material readiness resolved in a
single indexed round trip.

### 2. OCSP interception

Not present anywhere in the stack. `src/certcheck.cpp` is the only zsign
translation unit that includes `<openssl/ocsp.h>`; it is excluded from the build
(`ios/scripts/bootstrap-zsign.sh`). The app performs no OCSP suppression, and
`build.yml` asserts the symbol surface is what we expect.

### 3. Shared `.p12` distribution

Each device's material is minted from your own developer account and scoped to
that device's UDID. Nothing is shared. This is the difference between a
certificate that survives a leak and one that gets mass-revoked.

## Secrets handling

- Service-role key: Worker only. Never in the app, never in the portal.
- `ENCRYPTION_KEY`: 32 raw bytes base64. `deploy-worker.yml` validates length
  before deploying. Rotating it invalidates stored material — plan re-uploads.
- `ADMIN_API_KEY`: compared with a constant-time compare; the in-app admin unlock
  probes the server before storing, so a typo cannot persist.
- `INVITE_CODE`: constant-time compared; rate-limited at enrolment.

## Client-side protections

- Device token + admin key in Keychain with
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
- Signing material on disk with `.completeFileProtectionUntilFirstUserAuthentication`,
  in `Application Support` (not `Documents`), excluded from iCloud backup.
- Signed IPA lives in `Documents/Downloads` only between signing and install; it
  is re-verified against its SHA-256 and the zip magic before use.
- `NSAllowsLocalNetworking` is scoped to loopback; all remote traffic keeps full
  ATS validation.

## Audit events you should alert on

```sql
-- signing material issued to more than one device in a short window
select actor, count(*) from public.audit_log
where action = 'material.issued' and created_at > now() - interval '1 hour'
group by actor having count(*) > 3;

-- UDID/profile mismatches (someone uploading the wrong profile)
select * from public.audit_log
where action = 'material.udid_mismatch' order by created_at desc limit 50;

-- enrolment spikes
select date_trunc('hour', created_at), count(*) from public.audit_log
where action = 'enrol.created' group by 1 order by 1 desc limit 24;
```

## Reporting

If a certificate is suspected compromised: suspend the device in the dashboard
(revokes install capability immediately), then revoke the certificate in the
Apple Developer portal. Because material is per-device, revocation has a bounded
blast radius instead of taking down every subscriber.
