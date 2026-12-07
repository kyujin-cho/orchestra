import Libbox
import Library
import Perception
import SwiftUI

@MainActor
public struct NetBirdEndpointView: View {
    @Bindable var viewModel: NetBirdStatusViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showLogoutConfirmation = false
    let endpointTag: String
    /// Opened from orchestra://netbird/login: keep the view, and its login
    /// guidance, even while the endpoint is not running.
    let loginRequested: Bool

    public init(viewModel: NetBirdStatusViewModel, endpointTag: String, loginRequested: Bool = false) {
        self.viewModel = viewModel
        self.endpointTag = endpointTag
        self.loginRequested = loginRequested
    }

    private var endpoint: NetBirdEndpointData? {
        viewModel.endpoint(tag: endpointTag)
    }

    private var navigationTitleKey: LocalizedStringKey {
        viewModel.endpoints.count > 1 && !endpointTag.isEmpty ? "NetBird: \(endpointTag)" : "NetBird"
    }

    public var body: some View {
        WithPerceptionTracking {
            FormView {
                if let endpoint {
                    statusSection(endpoint)
                    if !endpoint.collisionWarning.isEmpty {
                        Section("Address Collision") {
                            Label(endpoint.collisionWarning, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    if endpoint.needsLogin {
                        loginSection
                    }
                    if !endpoint.lastError.isEmpty {
                        Section("Last Error") {
                            Text(endpoint.lastError)
                                .font(Font.system(.caption, design: .monospaced))
                                .foregroundStyle(.red)
                            #if !os(tvOS)
                                .textSelection(.enabled)
                            #endif
                        }
                    }
                    if endpoint.state != LibboxNetBirdStateIdle, !endpoint.needsLogin {
                        Section {
                            FormButton(role: .destructive) {
                                showLogoutConfirmation = true
                            } label: {
                                Label("Log out", systemImage: "rectangle.portrait.and.arrow.right").foregroundColor(.red)
                            }
                        }
                    }
                } else {
                    Section("Status") {
                        Text("NetBird status is available while the service is running with a profile that has this NetBird endpoint.")
                            .foregroundStyle(.secondary)
                    }
                    if loginRequested {
                        loginSection
                    }
                }
            }
            .navigationTitle(navigationTitleKey)
            .alert($viewModel.alert)
            .confirmationDialog("Log out of NetBird?", isPresented: $showLogoutConfirmation, titleVisibility: .visible) {
                Button("Log out", role: .destructive) {
                    Task {
                        await viewModel.logout(endpointTag: endpointTag)
                    }
                }
            } message: {
                Text("This device is removed from the NetBird network and needs a new login to rejoin.")
            }
            .onChangeCompat(of: endpoint == nil) { isNil in
                if isNil, !loginRequested {
                    dismiss()
                }
            }
        }
    }

    @ViewBuilder
    private func statusSection(_ endpoint: NetBirdEndpointData) -> some View {
        Section("Status") {
            FormTextItem("State", "power") {
                HStack(spacing: 6) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(stateColor(endpoint.state))
                    Text(stateText(endpoint.state))
                }
            }
            if !endpoint.managementURL.isEmpty {
                FormTextItem("Management", endpoint.managementURL)
            }
            if endpoint.isConnected {
                if !endpoint.localIPv4.isEmpty {
                    FormTextItem("IPv4", endpoint.localIPv4)
                }
                if !endpoint.localIPv6.isEmpty {
                    FormTextItem("IPv6", endpoint.localIPv6)
                }
                if !endpoint.fqdn.isEmpty {
                    FormTextItem("FQDN", endpoint.fqdn)
                }
                FormTextItem("Peers", "\(endpoint.connectedPeers) / \(endpoint.totalPeers)")
                if !endpoint.availableExitNodes.isEmpty || !endpoint.selectedExitNode.isEmpty {
                    FormNavigationLink {
                        NetBirdExitNodePickerView(viewModel: viewModel, endpointTag: endpointTag)
                    } label: {
                        HStack {
                            Label("Exit Node", systemImage: "arrow.triangle.turn.up.right.diamond")
                            Spacer()
                            Text(endpoint.selectedExitNode.isEmpty ? String(localized: "Disabled") : endpoint.selectedExitNode)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            if let expiry = endpoint.sessionExpiryDate {
                NetBirdSessionExpiryItem(expiry: expiry)
                #if os(iOS)
                    if endpoint.isConnected {
                        FormNavigationLink {
                            NetBirdLoginView(statusViewModel: viewModel, endpointTag: endpointTag, reauthenticate: true)
                        } label: {
                            Label("Renew Sign-In", systemImage: "arrow.clockwise.circle")
                        }
                    }
                #endif
            }
        }
    }

    private var loginSection: some View {
        Section {
            Label("Login required", systemImage: "key.fill")
                .foregroundStyle(.orange)
            #if os(iOS)
                FormNavigationLink {
                    NetBirdLoginView(statusViewModel: viewModel, endpointTag: endpointTag, reauthenticate: endpoint?.lastError.localizedCaseInsensitiveContains("expired") == true)
                } label: {
                    Label("Sign In", systemImage: "person.badge.key")
                }
            #else
                Text("Signing in to NetBird from this app is not available yet. To register this device, set \"setup_key\" on the netbird endpoint in your profile and restart the service. The device key is then kept in the app's shared container (config_path), so the setup key is only needed for the first login.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            #endif
        } header: {
            Text("Login")
        }
    }

    private func stateText(_ state: String) -> String {
        Self.stateText(state)
    }

    static func stateText(_ state: String) -> String {
        switch state {
        case LibboxNetBirdStateConnected: String(localized: "Connected")
        case LibboxNetBirdStateConnecting: String(localized: "Connecting")
        case LibboxNetBirdStateNeedsLogin: String(localized: "Needs Login")
        case LibboxNetBirdStateIdle: String(localized: "Idle")
        default: state
        }
    }

    private func stateColor(_ state: String) -> Color {
        switch state {
        case LibboxNetBirdStateConnected: .green
        case LibboxNetBirdStateNeedsLogin: .orange
        case LibboxNetBirdStateConnecting: .yellow
        default: Color(.systemGray)
        }
    }
}
