# GPL-3.0 obligations — read before you ship

Feather is licensed **GPL-3.0**. That licence travels with the code, and a fork
that is installed on other people's devices is distribution. This is not a
formality; the obligations are enforceable and the upstream project is active.

This document is a plain-language summary to help you get counsel's sign-off.
It is not legal advice.

---

## What you must do

### 1. Publish the complete corresponding source

If you distribute the built app (an `.ipa`, a TestFlight build, an OTA install,
a build handed to a subscriber), you must make the **complete corresponding
source code** available to every recipient, under GPL-3.0.

- Full source, not a diff against upstream.
- Including your modifications (`PlusStoreConfig`, the gate, the shop, the
  admin panel, the TabEnum/FeatherApp edits).
- A written offer is acceptable, but a public repository URL in the app is the
  standard practice and what upstream expects.

**Practical minimum:** a public Git repository containing this fork, with the
URL surfaced in the app's About screen.

### 2. Keep the licence and notices intact

- Do not remove or alter `LICENSE`.
- Do not remove upstream copyright headers from source files.
- If you add a licence file of your own, it must not contradict GPL-3.0 for the
  combined work.

### 3. Do not add restrictions

You may not add terms that restrict recipients from exercising GPL rights —
including "you may not redistribute this app", anti-tampering EULAs applied to
the GPL-covered code, or a store policy that forbids source sharing.

### 4. State changes

Modified files must carry prominent notices that you changed them and the date.
The fork's files already have header comments; add a date when you edit.

### 5. No warranty

GPL-3.0 §15–17 disclaims warranty. Say so where you describe the product.

## What you do NOT have to do

- You do not have to give your **backend** away. The Cloudflare Worker, Supabase
  schema, and your catalog data are separate works communicating over a network;
  GPL-3.0 has no network-copyleft clause (unlike AGPL). Keep them private if you
  want.
- You do not have to use the same licence for your own original, separate apps.
- You do not have to publish subscriber data, certificates, or keys. Ever.

## The trademark trap

GPL-3.0 §7 permits removal of attribution that implies endorsement, and
**trademark rights are explicitly excluded** from the licence grant. So:

- You may not ship this app **calling itself "Feather"** with upstream's icons
  and branding as though it were the official build.
- Rebranding is required, not optional politeness. This fork renames the product
  to PlusStore and must replace upstream app icons and the
  `thewonderofyou.Feather` bundle identifier.

Check `Feather.xcconfig` — it still carries the upstream bundle id
(`thewonderofyou.Feather`). **Change it before you build for distribution**, or
you will collide with the official app on device and misrepresent provenance.

## The piracy question — decide this before you ship

The fork's *technical* plumbing (signing, install, catalog) is legitimate and
identical whether the IPAs are yours or someone else's. What determines whether
you have a problem is **what is in the catalog**.

Legitimate uses:
- You distribute **your own** apps to your own users/testers.
- You are a studio distributing your own titles privately.
- Internal enterprise tooling for apps you own.

Not legitimate:
- Distributing App Store apps, paid apps, or other developers' IPAs.
- "Hidden sources" importing third-party registries to dodge takedowns.

The second category is copyright infringement regardless of the licence, and it
is the fastest route to Apple terminating your developer account and revoking
every certificate your subscribers depend on. The schema and Worker in this
stack are built around per-device entitlements precisely so you can prove what a
device was authorized to install — keep that property meaningful by only
cataloguing apps you have the right to distribute.

## Checklist before first distribution

- [ ] `Feather.xcconfig` bundle id changed from `thewonderofyou.Feather`
- [ ] App icon and name replaced (no upstream trademark)
- [ ] Public source repository for this fork exists and is current
- [ ] `LICENSE` present and unmodified in the repo
- [ ] Upstream copyright headers preserved
- [ ] About screen links to the source repository
- [ ] Warranty disclaimer present
- [ ] Catalog contains only apps you have distribution rights for
- [ ] Every subscriber device has a signed acceptance of your terms (optional,
      but it helps if a dispute arises)
