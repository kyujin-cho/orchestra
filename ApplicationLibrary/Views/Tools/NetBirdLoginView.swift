#if os(iOS)
    import Libbox
    import Library
    import Perception
    import SwiftUI
    import UIKit

    /// Signs a netbird endpoint in: SSO (PKCE or device code) or a setup key.
    /// Opened from the endpoint view, the orchestra://netbird/login deep link
    /// and the "needs login" and expiry notifications.
    @MainActor
    public struct NetBirdLoginView: View {
        var statusViewModel: NetBirdStatusViewModel
        @State private var viewModel = NetBirdLoginViewModel()
        let endpointTag: String
        /// Renew the session of a registered peer rather than register it.
        let reauthenticate: Bool

        public init(statusViewModel: NetBirdStatusViewModel, endpointTag: String, reauthenticate: Bool = false) {
            self.statusViewModel = statusViewModel
            self.endpointTag = endpointTag
            self.reauthenticate = reauthenticate
        }

        private var endpoint: NetBirdEndpointData? {
            statusViewModel.endpoint(tag: endpointTag)
        }

        /// The endpoint takes a JWT while it is connected (extending the
        /// session) or needs a login (restarting with it).
        private var acceptsSSO: Bool {
            guard let endpoint, !endpoint.managementURL.isEmpty else { return false }
            return endpoint.isConnected || endpoint.needsLogin
        }

        private var sessionExtend: Bool {
            guard let endpoint else { return reauthenticate }
            return reauthenticate || endpoint.isConnected || endpoint.sessionExpiresAt > 0 || endpoint.lastError.localizedCaseInsensitiveContains("expired")
        }

        private var statusKey: String {
            guard let endpoint else { return "" }
            return "\(endpoint.state)|\(endpoint.lastError)|\(endpoint.sessionExpiresAt)"
        }

        public var body: some View {
            WithPerceptionTracking {
                FormView {
                    statusSection
                    if endpoint != nil {
                        ssoSection
                        if endpoint?.needsLogin == true {
                            setupKeySection
                        }
                    }
                }
                .navigationTitle(reauthenticate ? "Renew NetBird Sign-In" : "NetBird Sign-In")
                .onAppear {
                    viewModel.statusChanged(endpoint)
                }
                .onChangeCompat(of: statusKey) {
                    viewModel.statusChanged(endpoint)
                }
                .onDisappear {
                    // The web authentication sheet covers this screen without
                    // removing it; only leaving the screen ends the sign-in.
                    if !viewModel.isPresentingWebSession {
                        viewModel.cancel()
                    }
                }
            }
        }

        @ViewBuilder
        private var statusSection: some View {
            Section {
                if let endpoint {
                    FormTextItem("State", "power") {
                        Text(NetBirdEndpointView.stateText(endpoint.state))
                    }
                    if !endpoint.managementURL.isEmpty {
                        FormTextItem("Management", endpoint.managementURL)
                    }
                    if let expiry = endpoint.sessionExpiryDate {
                        NetBirdSessionExpiryItem(expiry: expiry)
                    }
                    if endpoint.isConnected, !reauthenticate, viewModel.phase == .idle {
                        Text("This device is signed in. Sign in again to renew the session before it expires.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Start the service with the profile that has this NetBird endpoint, then sign in here. For a first sign-in, set \"jwt_from_platform\": true on the endpoint so it waits for this app.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text(endpointTag.isEmpty ? "NetBird" : "NetBird: \(endpointTag)")
            }
        }

        @ViewBuilder
        private var ssoSection: some View {
            Section {
                switch viewModel.phase {
                case .idle:
                    ssoButtons
                case .starting:
                    progressRow("Contacting the management server…")
                    cancelButton
                case .browser:
                    progressRow("Finish signing in on the sign-in page.")
                    cancelButton
                case let .deviceCode(userCode, url, expiresAt):
                    deviceCodeRows(userCode: userCode, url: url, expiresAt: expiresAt)
                case .submitting:
                    progressRow("Signing in to NetBird…")
                case .connecting:
                    progressRow("Connecting to NetBird…")
                case .succeeded:
                    Label("Signed in to NetBird", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case let .failed(message):
                    Label {
                        Text(message)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .foregroundStyle(.red)
                    ssoButtons
                }
            } header: {
                Text("Single Sign-On")
            } footer: {
                if viewModel.phase == .idle || viewModel.phase.isFailure {
                    Text("Sign in with your organization's account. Use the device code when the identity provider does not allow this app's sign-in redirect.")
                }
            }
        }

        @ViewBuilder
        private var ssoButtons: some View {
            if let endpoint {
                FormButton {
                    viewModel.startSSO(endpoint: endpoint, preferDeviceFlow: false, sessionExtend: sessionExtend)
                } label: {
                    Label(sessionExtend ? "Sign In Again with SSO" : "Sign In with SSO", systemImage: "person.badge.key")
                }
                .disabled(!acceptsSSO)
                FormButton {
                    viewModel.startSSO(endpoint: endpoint, preferDeviceFlow: true, sessionExtend: sessionExtend)
                } label: {
                    Label("Use Device Code Instead", systemImage: "number.square")
                }
                .disabled(!acceptsSSO)
                if !acceptsSSO {
                    Text("Sign-in is available when the endpoint is connected or needs a login.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        @ViewBuilder
        private func deviceCodeRows(userCode: String, url: String, expiresAt: Date?) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                Text("Confirm this code on the sign-in page:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(userCode)
                    .font(.system(.largeTitle, design: .monospaced).weight(.bold))
                    .textSelection(.enabled)
                    .accessibilityLabel(Text(userCode.map(String.init).joined(separator: " ")))
            }
            .padding(.vertical, 4)
            FormButton {
                UIPasteboard.general.string = userCode
            } label: {
                Label("Copy Code", systemImage: "doc.on.doc")
            }
            FormButton {
                viewModel.openVerificationPage()
            } label: {
                Label("Open Sign-In Page", systemImage: "safari")
            }
            Text(url)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let expiresAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("Code expires \(Self.relativeText(expiresAt, now: context.date))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            progressRow("Waiting for the sign-in…")
            cancelButton
        }

        @ViewBuilder
        private var setupKeySection: some View {
            Section {
                SecureField("Setup Key", text: $viewModel.setupKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .privacySensitive()
                    .disabled(viewModel.isBusy)
                    .onSubmit {
                        viewModel.submitSetupKey(endpointTag: endpointTag)
                    }
                FormButton {
                    viewModel.submitSetupKey(endpointTag: endpointTag)
                } label: {
                    Label("Register with Setup Key", systemImage: "key")
                }
                .disabled(viewModel.isBusy || viewModel.setupKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("Setup Key")
            } footer: {
                Text("A setup key registers this device once. It is not saved: later connections use the device key kept in the app's shared container.")
            }
        }

        private var cancelButton: some View {
            FormButton(role: .cancel) {
                viewModel.cancel()
            } label: {
                Text("Cancel")
            }
        }

        private func progressRow(_ title: LocalizedStringKey) -> some View {
            HStack(spacing: 10) {
                ProgressView()
                Text(title)
                    .foregroundStyle(.secondary)
            }
        }

        static func relativeText(_ date: Date, now: Date) -> String {
            if date <= now {
                return String(localized: "now")
            }
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            return formatter.localizedString(for: date, relativeTo: now)
        }
    }

    extension NetBirdLoginViewModel.Phase {
        var isFailure: Bool {
            if case .failed = self {
                return true
            }
            return false
        }
    }
#endif

/// The session deadline with a live countdown. Management sets it from the
/// server's peer login expiration; it is absent for setup-key peers.
struct NetBirdSessionExpiryItem: View {
    let expiry: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            FormTextItem("Session Expires", Self.text(expiry, now: context.date))
        }
    }

    static func text(_ date: Date, now: Date) -> String {
        if date <= now {
            return String(localized: "Expired")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        let relative = formatter.localizedString(for: date, relativeTo: now)
        return "\(relative) (\(date.formatted(date: .abbreviated, time: .shortened)))"
    }
}
