# idk plus — fork of Feather (integration map)

**This is a fork of [claration/feather](https://github.com/claration/feather),
which is licensed GPL-3.0.** Read `LICENSE-COMPLIANCE.md` before you distribute
anything built from it — the obligations are real and unavoidable.

Brand: **idk plus** (display name, bundle id `com.plusstore.app`, scheme
`idkplus`). The name lives in one place — `PlusStoreConfig.storeName` — so a
further rename is a one-line change plus the Info.plist/pbxproj display name.

Upstream commit this fork is based on: `c6711cff7760d4571bc4cad2d4ffaa7150363df2`
(upstream tag for v2.10.1).

---

## Files added by the fork

| File | Purpose |
|---|---|
| `Feather/Backend/PlusStore/PlusStoreConfig.swift` | Branding, API host, policy switches |
| `Feather/Backend/PlusStore/PlusStoreAPI.swift` | Typed client for the edge Worker |
| `Feather/Backend/PlusStore/PlusStoreGate.swift` | Launch gate, catalog cache, offline grace |
| `Feather/Views/PlusStore/PlusStoreGateView.swift` | Gate wrapper + lock screen |
| `Feather/Views/PlusStore/PlusStoreShopView.swift` | Subscriber storefront |
| `Feather/Views/PlusStore/PlusStoreAdminView.swift` | On-device dashboard |
| `web-admin/panel.html` | Web control panel (subscribers + certificates) |
| `web-admin/test-panel.mjs` | Playwright test driving the panel against a stub |

No `.pbxproj` edit is needed: the Feather target uses a
`PBXFileSystemSynchronizedRootGroup` (objectVersion 77), so anything dropped
under `Feather/` is compiled automatically. Verified against this commit.

## Files modified by the fork

Only two, and both are minimal:

### 1. `Feather/Views/TabView/TabEnum.swift`

- Adds `case shop` to the enum.
- `title`, `icon`, `view(for:)` gain one `case` each.
- `defaultTabs` becomes `[.shop, .library, .settings]` (was `[.sources, ...]`).

Pristine copy saved as `TabEnum.swift.orig` for three-way rebasing.

### 2. `Feather/FeatherApp.swift`

One substitution in `body`:

```diff
- VariedTabbarView()
+ PlusStoreGateView()
      .environment(\.managedObjectContext, storage.context)
      .onOpenURL(perform: _handleURL)
```

Pristine copy saved as `FeatherApp.swift.orig`.

### 3. `Feather/Views/TabView/Bars/ExtendedTabbarView.swift`  ⚠️ security-relevant

Upstream renders `TabSection("Sources")` listing **every repository by name and
icon**, plus an "Add Source" action. On a subscriber device that leaks the
operator's internal registry list — exactly what "hidden sources" is meant to
prevent. The section is now wrapped in `if _plusGate.isAdminUnlocked { … }`.

Pristine copy: `ExtendedTabbarView.swift.orig`.

### 4. `Feather/Views/TabView/Bars/TabbarView.swift`

Default selected tab was `.sources`; now `TabEnum.defaultTabs.first` (the store).
Pristine copy: `TabbarView.swift.orig`.

### 5. `Feather/Resources/Localizable.xcstrings`

48 new keys added, each with `en` + `ar` units. Upstream already ships Arabic
across 280 keys, so the fork only contributes its own strings. Existing keys
(including plural forms) are untouched.

## Rebasing onto a newer Feather release

```bash
cd feather-fork
git remote add upstream https://github.com/claration/feather.git
git fetch upstream
git diff --stat upstream/main -- Feather/Views/TabView/TabEnum.swift \
                               Feather/FeatherApp.swift
```

Because only two upstream files carry edits, a rebase is usually:

1. `git checkout upstream/main -- Feather/Views/TabView/TabEnum.swift Feather/FeatherApp.swift`
2. Re-apply the three edits above by hand (they are 10 lines total).
3. Re-run the localization merge — never overwrite `Localizable.xcstrings`
   wholesale, or you lose upstream translations and your own keys.

Things most likely to break upstream:

- `DownloadManager.startDownload(from:)` signature (fork calls it from
  `PlusStoreShopView.prepareInstall`). It currently returns a non-optional
  `Download`.
- `Color(hex:)` — currently **non-failable**, defined in
  `AltSourceKit/.../Color+Codable.swift`. Do not write `Color(hex: x) ??`
  fallbacks; they will not compile.
- `String.localized(_:)` / `LocalizedStringKey.localized(_:)` from NimbleKit —
  the fork's views rely on `Text(.localized("..."))`.
- `TabEnum.defaultTabs` being consumed by `VariedTabbarView`.

## What the fork deliberately does NOT change

- **Zsign and the signing pipeline.** Upstream's bundled `Zsign-Package` is used
  as-is. The fork does not reimplement signing, tweak injection, entitlements
  editing, or the Vapor install server.
- **Certificates, Library, Sources screens.** Reachable only in admin mode.
- **Upstream's install paths.** `itms-services` via the local Vapor server and
  the pairing-file/AFC conduit both remain untouched, so whatever install method
  works upstream keeps working here.

## Verification status

| Check | Status |
|---|---|
| Panel JS parses (`node --check`) | ✅ |
| Panel driven end-to-end by Playwright against a stub backend | ✅ 10/10 |
| Panel has no external resource refs (works offline) | ✅ |
| Localization JSON valid, Arabic added, upstream keys intact | ✅ 328 keys |
| Swift compiles | ❌ **not verified — needs macOS + Xcode** |
| Xcode project recognises new files | ✅ by construction (synchronized group) |

The Swift sources were written against the real upstream APIs, which were read
from this exact commit. Two errors were caught and fixed that way (non-failable
`Color(hex:)`, non-optional `startDownload`). Even so, a full type-check needs
Xcode; expect to fix a small number of issues on first build.
