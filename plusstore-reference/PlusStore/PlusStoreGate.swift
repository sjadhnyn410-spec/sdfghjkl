//
//  PlusStoreGate.swift
//  Feather
//
//  The launch gate. Owns gate state, catalog cache, and the lock policy.
//
//  Design note — why there is no DNS/mobileconfig check here:
//  The original brief used a per-user DoH `.mobileconfig` profile plus OCSP
//  blocking as both the auth signal and the revoke bypass. Neither is present.
//  A resolver setting cannot express "this device's subscription lapsed", and
//  suppressing Apple's revocation endpoints keeps revoked certificates alive.
//  The gate below validates a per-device credential against the edge API, which
//  is revocable, auditable, and cannot be spoofed by editing network settings.
//

import Foundation
import UIKit
import OSLog

@MainActor
final class PlusStoreGate: ObservableObject {

    static let shared = PlusStoreGate()

    enum Phase: Equatable {
        case idle
        case checking
        case unlocked(PSGate)
        case locked(PSGateFailure)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var apps: [PSApp] = []
    @Published private(set) var lastChecked: Date?
    @Published private(set) var isRefreshing = false

    /// Survives a `.checking` transition so an offline blip cannot demote an
    /// already-valid session. Only a hard server rejection locks the store.
    private var lastGoodGate: PSGate?

    private let api = PlusStoreAPI.shared
    /// A cached validation younger than this keeps the store usable offline.
    private let gracePeriod: TimeInterval = 300 * 4

    private init() {}

    // MARK: Derived state

    var isUnlocked: Bool {
        if case .unlocked = phase { return true }
        return false
    }

    var gate: PSGate? {
        if case .unlocked(let gate) = phase { return gate }
        return nil
    }

    var isAdminUnlocked: Bool {
        UserDefaults.standard.bool(forKey: PlusStoreConfig.Keys.adminUnlocked)
    }

    /// Sources are hidden unless the operator has unlocked admin mode.
    var showsSourcesTab: Bool {
        !PlusStoreConfig.hideSourcesFromSubscribers || isAdminUnlocked
    }

    // MARK: Gate

    /// Call on launch, on foreground, and before any signing operation.
    func validate(force: Bool = false) async {
        if !force, let last = lastChecked, Date().timeIntervalSince(last) < 5 { return }

        phase = .checking
        do {
            let result = try await api.verify()
            guard result.valid else {
                lock(.from(reason: result.reason))
                return
            }
            lastChecked = Date()
            lastGoodGate = result
            phase = .unlocked(result)
            persist(gate: result)
            await refreshCatalog()
        } catch let error as PSAPIError {
            if case .notEntitled(let reason) = error {
                lock(mapNotEntitled(reason))
                return
            }
            // Transport or server error: stay unlocked if a recent validation
            // exists, otherwise show the offline lock.
            if let cached = lastGoodGate, let last = lastChecked,
               Date().timeIntervalSince(last) < gracePeriod {
                phase = .unlocked(cached)
            } else if let cached = loadPersistedGate(),
                      Date().timeIntervalSince(cached.checkedAt) < gracePeriod {
                lastGoodGate = cached.gate
                lastChecked = cached.checkedAt
                phase = .unlocked(cached.gate)
            } else {
                lock(.offline)
            }
        } catch {
            lock(.offline)
        }
    }

    /// Throws when the store is not usable. Signing paths call this so a lapsed
    /// subscriber cannot produce an installable binary.
    func assertUnlocked() throws {
        guard isUnlocked else {
            if case .locked(let failure) = phase { throw failure }
            throw PSGateFailure.offline
        }
    }

    func refreshCatalog() async {
        guard isUnlocked else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            apps = try await api.catalog()
        } catch {
            // A catalog failure must not revoke a valid session; the next gate
            // check will surface a real revocation.
            Logger.misc.error("idk plus catalog refresh failed: \(error.localizedDescription)")
        }
    }

    /// Adopts a token handed over by the activation portal
    /// (`plusstore://auth?token=…`) and immediately re-validates.
    func adopt(token: String) async {
        guard token.count == 64, token.allSatisfy(\.isHexDigit) else {
            lock(.notRegistered)
            return
        }
        await api.storeToken(token)
        await validate(force: true)
    }

    func signOut() {
        Task { await api.clearToken() }
        UserDefaults.standard.removeObject(forKey: PlusStoreConfig.Keys.cachedGate)
        UserDefaults.standard.removeObject(forKey: PlusStoreConfig.Keys.lastGateCheck)
        lastGoodGate = nil
        lastChecked = nil
        apps = []
        lock(.notRegistered)
    }

    // MARK: Admin

    /// Admin mode is a UI affordance for the operator's own device. It does not
    /// grant server-side privilege: the edge Worker checks `X-Admin-Key` on every
    /// admin route, and that key is never shipped in the binary.
    func unlockAdmin() {
        UserDefaults.standard.set(true, forKey: PlusStoreConfig.Keys.adminUnlocked)
        objectWillChange.send()
    }

    func lockAdmin() {
        UserDefaults.standard.set(false, forKey: PlusStoreConfig.Keys.adminUnlocked)
        objectWillChange.send()
    }

    // MARK: Private

    private func lock(_ failure: PSGateFailure) {
        phase = .locked(failure)
    }

    private func mapNotEntitled(_ reason: String) -> PSGateFailure {
        // The API returns the localized detail string; map back to the enum via
        // the keys the API itself uses so the lock screen can render title+body.
        for candidate in [PSGateFailure.notRegistered, .pending, .suspended, .expired] {
            if reason == candidate.detailKey { return candidate }
        }
        return .notRegistered
    }

    private struct Persisted: Codable {
        let gate: PSGate
        let checkedAt: Date
    }

    private func persist(gate: PSGate) {
        guard let data = try? JSONEncoder().encode(Persisted(gate: gate, checkedAt: Date())) else { return }
        UserDefaults.standard.set(data, forKey: PlusStoreConfig.Keys.cachedGate)
    }

    private func loadPersistedGate() -> Persisted? {
        guard let data = UserDefaults.standard.data(forKey: PlusStoreConfig.Keys.cachedGate),
              let decoded = try? JSONDecoder().decode(Persisted.self, from: data) else { return nil }
        return decoded
    }
}
