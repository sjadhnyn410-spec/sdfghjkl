//
//  PlusStoreConfig.swift
//  Feather
//
//  PlusStore fork — single source of truth for the edge integration.
//
//  Everything brand-specific, endpoint-specific and policy-specific lives here
//  so the rest of the fork stays a thin layer over upstream Feather. When you
//  rebase onto a newer Feather release, this file and the files listed in
//  patches/README.md are the only ones you should need to reconcile.
//

import Foundation

enum PlusStoreConfig {

    // MARK: - Branding

    /// Brand. Change these three values to rename the whole app surface — the
    /// storefront title, the account sheet header and the admin panel all read
    /// from here rather than hardcoding a name.
    static let storeName = "idk plus"
    static let storeNameArabic = "آي دي كي بلس"
    /// Used for the URL scheme (`idkplus://auth?token=…`). Must match the
    /// CFBundleURLSchemes entry in Info.plist.
    static let urlScheme = "idkplus"
    static let supportEmail = "support@yourdomain.com"
    static let activationPortal = URL(string: "https://yourdomain.com/activate")!

    // MARK: - Edge API

    /// Cloudflare Worker from the PlusStore stack (`worker/worker.js`).
    /// All catalog and gate traffic goes through this host; the fork never
    /// talks to Supabase directly and therefore never holds a service key.
    static let apiBase = URL(string: "https://plusstore-edge.ewfeweaawdeq.workers.dev")!

    /// Request timeout for gate checks. The gate is called on every foreground,
    /// so it must fail fast rather than hold up the UI.
    static let gateTimeout: TimeInterval = 12

    // MARK: - Policy

    /// When true, the Sources tab and "add repository" affordances are hidden
    /// from everyone except an unlocked admin. This is the "hidden sources"
    /// behaviour: subscribers browse the curated catalog, not raw registries.
    ///
    /// This is a *product* decision, not a security boundary — a determined user
    /// on a jailbroken device can still reach Feather's upstream UI. The real
    /// boundary is that the edge API only ever returns catalog rows the device
    /// is entitled to (see worker.js `handleCatalog`).
    static let hideSourcesFromSubscribers = true

    /// Allow subscriber-side IPA import when entitlement checks are unavailable.
    /// Set false for a locked-down deployment where only curated apps install.
    static let allowManualIPAImport = true

    /// Require a successful gate check before allowing any signing operation.
    static let requireGateBeforeSigning = true

    // MARK: - Storage keys

    enum Keys {
        static let deviceToken = "plusstore.deviceToken"
        static let adminUnlocked = "plusstore.adminUnlocked"
        static let cachedGate = "plusstore.cachedGate"
        static let lastGateCheck = "plusstore.lastGateCheck"
    }
}
