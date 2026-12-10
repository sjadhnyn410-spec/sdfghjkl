//
//  PlusStoreShopView.swift
//  Feather
//
//  The subscriber-facing storefront for "idk plus".
//
//  Layout order (deliberate):
//    1. Brand header + activation status strip
//    2. Featured row (horizontal, most recent build)
//    3. "All apps" grouped list
//    4. Empty / locked states
//
//  Why a separate view instead of restyling SourcesView: Feather's Sources tab is
//  built around user-managed repository URLs. A curated store needs the opposite —
//  a fixed catalog with no URL surface at all.
//

import SwiftUI
import NukeUI
import OSLog

struct PlusStoreShopView: View {
    @EnvironmentObject private var gate: PlusStoreGate
    @State private var query = ""
    @State private var selected: PSApp?
    @State private var showAccount = false

    private var filtered: [PSApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return gate.apps }
        return gate.apps.filter {
            $0.nameAr.localizedStandardContains(trimmed)
            || $0.nameEn.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Most recently built apps, newest first — the horizontal "featured" rail.
    private var featured: [PSApp] {
        Array(gate.apps.sorted { $0.build.buildNumber > $1.build.buildNumber }.prefix(6))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    brandHeader

                    if !gate.isUnlocked {
                        checkingState
                    } else if gate.apps.isEmpty {
                        emptyState
                    } else {
                        if query.isEmpty && !featured.isEmpty {
                            featuredRail
                        }
                        allAppsSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 34)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: Text(.localized("Search apps")))
            .refreshable { await gate.refreshCatalog() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAccount = true
                    } label: {
                        Image(systemName: "person.crop.circle")
                    }
                    .accessibilityLabel(Text(.localized("Account")))
                }

                if gate.isAdminUnlocked {
                    ToolbarItem(placement: .topBarLeading) {
                        NavigationLink {
                            PlusStoreAdminView()
                                .environmentObject(gate)
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .accessibilityLabel(Text(.localized("Control panel")))
                    }
                }
            }
        }
        .sheet(item: $selected) { app in
            PlusStoreAppSheet(app: app)
                .environmentObject(gate)
        }
        .sheet(isPresented: $showAccount) {
            PlusStoreAccountView()
                .environmentObject(gate)
        }
    }

    // MARK: - Header

    private var brandHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 11) {
                PlusStoreMark(size: 40)

                VStack(alignment: .leading, spacing: 1) {
                    Text(PlusStoreConfig.storeName)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.primary)
                    Text(PlusStoreConfig.storeNameArabic)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if gate.isRefreshing {
                    ProgressView().controlSize(.small)
                }
            }

            // Status strip: replaces "is my DNS active" with the only answer that
            // matters — when access expires and whether signing is ready.
            if let g = gate.gate {
                HStack(spacing: 8) {
                    Circle()
                        .fill(g.signingReady == true ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)

                    Text(statusLine(for: g))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }
        .padding(.top, 4)
    }

    private func statusLine(for g: PSGate) -> String {
        if let expiry = g.expiresAt {
            return "\(String.localized("Activation expires")) \(expiry.formatted(date: .abbreviated, time: .omitted))"
        }
        return g.signingReady == true
            ? String.localized("Ready on this device")
            : String.localized("Not available")
    }

    // MARK: - Featured rail

    private var featuredRail: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(.localized("Featured"))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(featured) { app in
                        Button {
                            selected = app
                        } label: {
                            featuredCard(app)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 1)
            }
        }
    }

    private func featuredCard(_ app: PSApp) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ZStack {
                LinearGradient(
                    colors: [Color(hex: app.accentHex), .purple],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )

                if let url = app.iconURL {
                    LazyImage(url: url) { state in
                        if let image = state.image {
                            image.resizable().scaledToFill()
                        } else {
                            Text(String(app.displayName.prefix(1)))
                                .font(.system(size: 34, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                        }
                    }
                } else {
                    Text(String(app.displayName.prefix(1)))
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 152, height: 152)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(app.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("v\(app.build.version) · \(app.build.sizeLabel)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 152, alignment: .leading)
        }
    }

    // MARK: - All apps

    private var allAppsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle(query.isEmpty ? .localized("All apps") : .localized("Results"))
                Spacer()
                Text("\(filtered.count)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }

            if filtered.isEmpty {
                Text(.localized("No matching apps."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 34)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(filtered.enumerated()), id: \.element.id) { index, app in
                        Button {
                            selected = app
                        } label: {
                            PlusStoreAppRow(app: app)
                        }
                        .buttonStyle(.plain)

                        if index < filtered.count - 1 {
                            Divider().padding(.leading, 68)
                        }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15, weight: .bold))
            .foregroundStyle(.primary)
    }

    // MARK: - States

    private var checkingState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(.localized("Verifying your device…"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 70)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.tertiary)
            Text(.localized("No apps available yet"))
                .font(.headline)
            Text(.localized("Your device is activated, but no apps have been granted to it yet."))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Button {
                Task { await gate.refreshCatalog() }
            } label: {
                Text(.localized("Refresh"))
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }
}

// MARK: - Row

struct PlusStoreAppRow: View {
    let app: PSApp

    var body: some View {
        HStack(spacing: 12) {
            icon

            VStack(alignment: .leading, spacing: 2) {
                Text(app.displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(localeSubtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Text("v\(app.build.version)")
                    Text("·")
                    Text(app.build.sizeLabel)
                    Text("·")
                    Text("iOS \(app.build.minOS)+")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 4)

            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 21))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private var localeSubtitle: String {
        let isArabic = Locale.current.language.languageCode?.identifier == "ar"
        return (isArabic ? app.subtitleAr : app.subtitleEn) ?? app.nameEn
    }

    private var icon: some View {
        Group {
            if let url = app.iconURL {
                LazyImage(url: url) { state in
                    if let image = state.image {
                        image.resizable().scaledToFill()
                    } else {
                        monogram
                    }
                }
            } else {
                monogram
            }
        }
        .frame(width: 46, height: 46)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var monogram: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: app.accentHex), .purple],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(String(app.displayName.prefix(1)))
                .font(.system(size: 19, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
    }
}

// MARK: - Detail

struct PlusStoreAppSheet: View {
    let app: PSApp

    @EnvironmentObject private var gate: PlusStoreGate
    @Environment(\.dismiss) private var dismiss

    @State private var isPreparing = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(LinearGradient(colors: [Color(hex: app.accentHex), .purple],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 88, height: 88)
                        .overlay(
                            Text(String(app.displayName.prefix(1)))
                                .font(.system(size: 40, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                        )
                        .padding(.top, 10)

                    VStack(spacing: 4) {
                        Text(app.displayName)
                            .font(.title3.weight(.bold))
                        Text(app.nameEn)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 0) {
                        metric(.localized("Version"), app.build.version)
                        Divider().frame(height: 28)
                        metric(.localized("Size"), app.build.sizeLabel)
                        Divider().frame(height: 28)
                        metric(.localized("Requires"), "iOS \(app.build.minOS)+")
                    }
                    .padding(.vertical, 12)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 13, style: .continuous))

                    if let notes = app.build.releaseNotesAr, !notes.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(.localized("What's new"))
                                .font(.subheadline.weight(.semibold))
                            Text(notes)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineSpacing(3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }

                    Text(.localized("The package is downloaded and signed on this device with your own certificate, then installed directly. No file passes through an external signing server."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.horizontal, 4)

                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }

                    Button {
                        prepareInstall()
                    } label: {
                        HStack(spacing: 8) {
                            if isPreparing { ProgressView().tint(.white) }
                            Image(systemName: "arrow.down.app.fill")
                            Text(.localized("Sign & Install"))
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.accentColor,
                                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .disabled(isPreparing || !gate.isUnlocked)
                    .opacity(isPreparing || !gate.isUnlocked ? 0.55 : 1)

                    Spacer(minLength: 10)
                }
                .padding(.horizontal, 20)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(app.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Text(.localized("Close")) }
                        .foregroundStyle(.secondary)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
    }

    /// Hands the resolved URL to Feather's own DownloadManager. The rest of the
    /// pipeline — extraction, zsign signing, install — is upstream Feather.
    ///
    /// Re-checking the gate here is the important part: it is the last cheap
    /// moment to stop a device that was revoked while the app was open.
    private func prepareInstall() {
        errorText = nil
        isPreparing = true

        Task {
            defer { isPreparing = false }
            do {
                try gate.assertUnlocked()
                let url = try await PlusStoreAPI.shared.resolveInstallURL(buildID: app.build.id)
                // Upstream returns a Download (non-optional) and dedupes by URL,
                // so a double tap resumes rather than starting a second download.
                _ = DownloadManager.shared.startDownload(from: url)
            } catch let failure as PSGateFailure {
                errorText = String(localized: String.LocalizationValue(failure.detailKey))
                await gate.validate(force: true)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

// MARK: - Account

struct PlusStoreAccountView: View {
    @EnvironmentObject private var gate: PlusStoreGate
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let g = gate.gate {
                    Section {
                        LabeledContent(Text(.localized("Device")), value: g.deviceName ?? "—")
                        LabeledContent(Text(.localized("Identifier")), value: g.udidMasked ?? "—")
                        if let expiry = g.expiresAt {
                            LabeledContent(Text(.localized("Activation expires")),
                                           value: expiry.formatted(date: .long, time: .omitted))
                        }
                        LabeledContent(Text(.localized("Signing certificate")),
                                       value: g.signingReady == true
                                            ? String.localized("Ready on this device")
                                            : String.localized("Not available"))
                    }

                    Section {
                        Button {
                            gate.signOut()
                            dismiss()
                        } label: {
                            Text(.localized("Sign out of this device"))
                                .foregroundStyle(.red)
                        }
                    } footer: {
                        Text(.localized("Signing out does not remove your device from the control panel. Contact support for full deactivation."))
                    }
                } else {
                    Text(.localized("Verifying your device…"))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(Text(PlusStoreConfig.storeName))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Text(.localized("Close")) }
                        .foregroundStyle(.secondary)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
