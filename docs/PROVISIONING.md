# Provisioning Runbook (Ad Hoc)

Ad Hoc is the only Apple-supported way to get a build onto a specific iPhone
outside the App Store, without an MDM. It has hard constraints you must design
around, not fight.

---

## The constraints

| Constraint | Value | Consequence |
|---|---|---|
| Devices per membership year | 100 | Deleting a device does **not** free a slot until renewal |
| Profile lifetime | 12 months | App stops launching at expiry |
| Certificate lifetime | 12 months | Must re-sign all builds after renewal |
| Revocation | Immediate, device-wide | One leaked `.p12` kills every install using it |

Because revocation is instant and total, the architecture **never** shares a
`.p12` across subscribers. Each device gets material scoped to it.

## Collecting UDIDs

There is no API. Three supported paths:

1. **Finder** — connect the device, click the device name line repeatedly to
   reveal the serial/UDID, right-click → Copy.
2. **Xcode** — Window → Devices and Simulators → identifier column.
3. **Your portal** — after the app is installed, the Account sheet displays the
   masked vendor ID. That is *not* the UDID; it is only useful as a cross-check.

Ask users to send the 40-char hex UDID. Reject anything shorter than 8 chars at
the Worker (`^[0-9A-Fa-f]{8,64}$`) and anything that is obviously not hex.

## Generating a certificate

In **Certificates, Identifiers & Profiles**:

1. *Certificates → +* → **Apple Distribution** (or **iOS Distribution**), Ad Hoc.
2. Upload the CSR from Keychain Access (*Certificate Assistant → Request a
   Certificate From a Certificate Authority*).
3. Download the `.cer`, double-click to import, then in Keychain Access export
   the certificate **with its private key** as `.p12`. Set a strong password —
   this is the `p12_password` the Worker seals separately.

## Generating the profile

1. *Profiles → +* → **Ad Hoc**.
2. Select the App ID (must match `apps.bundle_id`).
3. Select the distribution certificate from above.
4. **Select every device** that should be able to install this build, or the
   install fails with "cannot be installed at this time".
5. Name it, download the `.mobileprovision`.

## Attaching to a subscriber

In the app's admin dashboard → device row → **رفع شهادة**:

- `.p12` file
- `.mobileprovision` file
- password
- expiry date (copy it from the portal — default 12 months)

The Worker reads `ProvisionedDevices` out of the profile text and stores it in
`signing_material.provisioned_udids`. On issue, it refuses if the requesting
device's UDID is absent from that list — catching the single most common cause of
"install failed" tickets before the download even starts.

## Automating with fastlane

`fastlane sigh` can regenerate the Ad Hoc profile when the device list changes.
Keep the API key out of the repo:

```ruby
# fastlane/Fastfile  (excerpt)
lane :adhoc_profile do
  api_key = app_store_connect_api_key(
    key_id: ENV["ASC_KEY_ID"],
    issuer_id: ENV["ASC_ISSUER_ID"],
    key_filepath: ENV["ASC_KEY_PATH"]   # injected by CI secret
  )
  sigh(
    adhoc: true,
    app_identifier: ENV["APP_BUNDLE_ID"],
    api_key: api_key,
    force: true,
    output_path: "./build"
  )
end
```

Then upload the resulting `.p12`/`.mobileprovision` through the admin API:

```bash
curl -X PUT "https://api.yourdomain.com/v1/admin/devices/${DEVICE_ID}/material" \
  -H "X-Admin-Key: ${ADMIN_API_KEY}" \
  -F "p12=@dist.p12" \
  -F "provision=@dist.mobileprovision" \
  -F "password=${P12_PASSWORD}" \
  -F "expires_at=2027-12-10T00:00:00Z"
```

## Renewal checklist

When the membership renews:

1. Re-issue the distribution certificate.
2. Regenerate profiles (device list resets to 100 available slots — re-add).
3. Re-upload material per device:
   ```sql
   -- which devices need attention?
   select d.id, d.device_name, d.udid, d.expires_at, s.expires_at as material_expires
   from public.devices d
   left join lateral (
     select expires_at from public.signing_material m
     where m.device_id = d.id order by expires_at desc limit 1
   ) s on true
   where d.status = 'active'
     and (s.expires_at is null or s.expires_at < now() + interval '30 days');
   ```
4. Existing installs keep working until the *old* certificate expires; new
   installs use the new one. The app shows the expiry date in the Account sheet
   so users can be warned before it lapses.
