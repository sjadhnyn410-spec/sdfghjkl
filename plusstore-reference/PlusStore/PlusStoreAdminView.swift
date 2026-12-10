//
//  PlusStoreAdminView.swift
//  Feather
//
//  On-device control panel for "idk plus".
//
//  Layout follows the operator's actual workflow rather than a flat list:
//
//    1. DEVICE      — what this phone is and when it expires
//    2. CATALOG     — refreshed counts and version
//    3. ADVANCED    — upstream Feather surfaces (repositories, certificates),
//                     only reachable because admin mode is on
//    4. DANGER      — lock / sign out
//
//  SCOPE: this panel is a dashboard, not the authority. Anything it can do, the
//  edge Worker must also allow, and the Worker checks a server-side admin key on
//  every call. Subscriber and certificate management lives in web-admin/panel.html
//  because an operator should not carry every subscriber's key on their phone.
//

import SwiftUI
import OSLog

struct PlusStoreAdminView: View {
    @EnvironmentObject private var gate: PlusStoreGate

    @State private var adminKey = ""
    @State private var unlockedLocally = false
    @State private var loginError: String?
    @State private var stats: PlusStoreStats?
    @State private var isLoading = false
    @State private var confirmSignOut = false

    var body: some View {
        Group {
            if unlockedLocally {
                dashboard
            } else {
                loginForm
            }
        }
        .navigationTitle(Text(.localized("Control panel")))
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Login

    private var loginForm: some View {
        ScrollView {
            VStack(spacing: 16) {
                PlusStoreMark(size: 52)
                    .padding(.top, 26)

                VStack(spacing: 5) {
                    Text(PlusStoreConfig.storeName)
                        .font(.headline)
                    Text(.localized("Control panel"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(.localized("Enter the admin key to reach the control panel."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 22)

                SecureField(Text(.localized("Admin key")), text: $adminKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.footnote, design: .monospaced))
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .padding(.horizontal, 20)

                if let loginError {
                    Label(loginError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }

                Button {
                    unlock()
                } label: {
                    HStack(spacing: 8) {
                        if isLoading { ProgressView().tint(.white) }
                        Text(.localized("Unlock"))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Color.accentColor,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .disabled(isLoading || adminKey.isEmpty)
                .opacity(isLoading || adminKey.isEmpty ? 0.55 : 1)
                .padding(.horizontal, 20)

                Text(.localized("The key is validated against the server before it is accepted. A wrong key fails here rather than persisting."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                    .padding(.top, 4)
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    // MARK: - Dashboard

    private var dashboard: some View {
        List {
            deviceSection
            catalogSection
            advancedSection
            dangerSection
        }
        .listStyle(.insetGrouped)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .task { await refresh() }
        .refreshable { await refresh() }
        .alert(Text(.localized("Sign out of this device")), isPresented: $confirmSignOut) {
            Button(Text(.localized("Close")), role: .cancel) {}
            Button(Text(.localized("Sign out of this device")), role: .destructive) {
                gate.signOut()
            }
        } message: {
            Text(.localized("Signing out does not remove your device from the control panel. Contact support for full deactivation."))
        }
    }

    // 1 — DEVICE
    private var deviceSection: some View {
        Section {
            if let g = gate.gate {
                LabeledContent(Text(.localized("Device")), value: g.deviceName ?? "—")
                LabeledContent(Text(.localized("Identifier")), value: g.udidMasked ?? "—")
                if let expiry = g.expiresAt {
                    LabeledContent(Text(.localized("Activation expires")),
                                   value: expiry.formatted(date: .abbreviated, time: .omitted))
                }
                HStack {
                    Text(.localized("Signing certificate"))
                    Spacer()
                    if g.signingReady == true {
                        Label(String.localized("Ready on this device"), systemImage: "checkmark.seal.fill")
                            .labelStyle(.titleAndIcon)
                            .font(.footnote)
                            .foregroundStyle(.green)
                    } else {
                        Label(String.localized("Not available"), systemImage: "xmark.seal")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(.localized("Verifying your device…"))
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(.localized("This device"))
        }
    }

    // 2 — CATALOG
    private var catalogSection: some View {
        Section {
            if let stats {
                LabeledContent(Text(.localized("Entitled apps")), value: "\(stats.appCount)")
                LabeledContent(Text(.localized("Catalog version")),
                               value: stats.generatedAt.formatted(date: .abbreviated, time: .shortened))
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(.localized("Loading…")).foregroundStyle(.secondary)
                }
            }

            Button {
                Task { await refresh() }
            } label: {
                Label(Text(.localized("Refresh catalog")), systemImage: "arrow.clockwise")
            }
            .disabled(isLoading)
        } header: {
            Text(.localized("Catalog"))
        } footer: {
            Text(.localized("The catalog comes from the edge API, filtered by this device's entitlements. Repository URLs never reach the client."))
        }
    }

    // 3 — ADVANCED (upstream surfaces)
    private var advancedSection: some View {
        Section {
            // SourcesView supplies its own NBNavigationView, so it is pushed
            // without an extra title to avoid a double navigation bar.
            NavigationLink {
                SourcesView()
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                Label(Text(.localized("Manage repositories")), systemImage: "globe.desk")
            }

            NavigationLink {
                CertificatesView()
            } label: {
                Label(Text(.localized("Certificates on this device")),
                      systemImage: "person.text.rectangle")
            }

            NavigationLink {
                AboutView()
            } label: {
                Label(Text(.localized("About")), systemImage: "info.circle")
            }
        } header: {
            Text(.localized("Advanced"))
        } footer: {
            Text(.localized("These screens come from Feather. Repository URLs are internal and are never sent to subscriber devices."))
        }
    }

    // 4 — DANGER
    private var dangerSection: some View {
        Section {
            Button {
                gate.lockAdmin()
                unlockedLocally = false
                adminKey = ""
                stats = nil
            } label: {
                Label(Text(.localized("Lock control panel")), systemImage: "lock.fill")
                    .foregroundStyle(.orange)
            }

            Button {
                confirmSignOut = true
            } label: {
                Label(Text(.localized("Sign out of this device")), systemImage: "rectangle.portrait.and.arrow.right")
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - Actions

    private func refresh() async {
        isLoading = true
        defer { isLoading = false }
        await gate.refreshCatalog()
        stats = PlusStoreStats(appCount: gate.apps.count, generatedAt: Date())
    }

    /// Validates the key server-side, then unlocks admin UI affordances locally.
    /// The key lives in view state only, so leaving the screen discards it.
    private func unlock() {
        loginError = nil
        isLoading = true

        Task {
            defer { isLoading = false }

            var req = URLRequest(url: PlusStoreConfig.apiBase.appendingPathComponent("v1/admin/sources"))
            req.httpMethod = "GET"
            req.setValue(adminKey, forHTTPHeaderField: "x-admin-key")
            req.timeoutInterval = PlusStoreConfig.gateTimeout

            do {
                let (_, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    loginError = String.localized("Unexpected response from the server.")
                    return
                }
                if http.statusCode == 200 {
                    gate.unlockAdmin()
                    unlockedLocally = true
                    adminKey = ""
                } else {
                    loginError = String.localized("The key is incorrect or the server is unreachable.")
                }
            } catch {
                loginError = String.localized("Could not reach the server.")
            }
        }
    }
}

struct PlusStoreStats {
    let appCount: Int
    let generatedAt: Date
}
