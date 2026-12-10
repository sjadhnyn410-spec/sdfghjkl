//
//  PlusStoreGateView.swift
//  Feather
//
//  Wraps Feather's existing root UI in the idk plus gate. When locked, no part
//  of the upstream app is reachable — the tab bar, sources, certificates and
//  library are all behind this view.
//
//  Mount it in FeatherApp.swift by replacing `VariedTabbarView()` with
//  `PlusStoreGateView()` (see patches/README.md).
//

import SwiftUI

struct PlusStoreGateView: View {
    @StateObject private var gate = PlusStoreGate.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch gate.phase {
            case .idle, .checking:
                PlusStoreLaunchView()

            case .locked(let failure):
                PlusStoreLockView(failure: failure)

            case .unlocked:
                // Sources is injected into the tab bar only when the operator has
                // unlocked admin mode; subscribers never see a repository tab.
                VariedTabbarView()
                    .environmentObject(gate)
                    .id(gate.isAdminUnlocked)   // rebuild tabs on admin toggle
            }
        }
        .animation(.easeInOut(duration: 0.25), value: gate.phase)
        .task { await gate.validate(force: true) }
        .onChange(of: scenePhase) { _, phase in
            // Re-validate on every foreground. This is what the DNS-profile
            // design was trying to achieve, done with a credential.
            if phase == .active {
                Task { await gate.validate() }
            }
        }
        .onOpenURL { url in
            // `feather` is kept as an accepted alias so links minted before the rename
        // keep working; `idkplus` is the primary scheme.
        let accepted = [PlusStoreConfig.urlScheme, "feather", "plusstore"]
        guard let scheme = url.scheme, accepted.contains(scheme) else { return }
            guard url.host == "auth" else { return }
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            if let token = components?.queryItems?.first(where: { $0.name == "token" })?.value {
                Task { await gate.adopt(token: token) }
            }
        }
    }
}

// MARK: - Launch

struct PlusStoreLaunchView: View {
    var body: some View {
        VStack(spacing: 20) {
            PlusStoreMark(size: 62)
            ProgressView()
                .scaleEffect(1.05)
            Text(.localized("Verifying your device…"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Lock

struct PlusStoreLockView: View {
    let failure: PSGateFailure

    @State private var retrying = false

    var body: some View {
        VStack(spacing: 22) {
            Spacer()

            ZStack {
                Circle()
                    .fill(Color.red.opacity(0.1))
                    .frame(width: 88, height: 88)
                Image(systemName: "lock.shield")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.red)
            }

            VStack(spacing: 9) {
                Text(.localized(failure.messageKey))
                    .font(.headline)
                    .multilineTextAlignment(.center)

                Text(.localized(failure.detailKey))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .padding(.horizontal, 26)
            }

            Spacer()

            VStack(spacing: 10) {
                Button {
                    retrying = true
                    Task {
                        await PlusStoreGate.shared.validate(force: true)
                        retrying = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if retrying { ProgressView().tint(.white) }
                        Text(.localized("Try again"))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .disabled(retrying)

                Link(destination: PlusStoreConfig.activationPortal) {
                    Text(.localized("Open activation portal"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Mark

struct PlusStoreMark: View {
    var size: CGFloat = 44

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(
                    LinearGradient(colors: [Color(red: 0.31, green: 0.55, blue: 0.99),
                                            Color(red: 0.48, green: 0.36, blue: 1.0)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .frame(width: size, height: size)
                .shadow(color: .blue.opacity(0.4), radius: size * 0.3, y: size * 0.15)

            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
        }
        .accessibilityHidden(true)
    }
}
