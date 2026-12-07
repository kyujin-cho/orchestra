#if os(iOS)
    import AuthenticationServices
    import Foundation
    import Libbox
    import Library
    import Perception
    import SwiftUI
    import UIKit

    /// Runs a NetBird sign-in from the containing app (decision D8,
    /// orchestra#23): an SSO login (PKCE in an ASWebAuthenticationSession, or
    /// the device flow) whose JWT goes to the netbird endpoint with
    /// NetBirdSubmitJWT, or a setup key with NetBirdSubmitSetupKey. Neither the
    /// token nor the setup key is stored or logged.
    @MainActor
    @Perceptible
    public final class NetBirdLoginViewModel: BaseViewModel {
        public enum Phase: Equatable {
            case idle
            /// Asking management for the identity provider's flow.
            case starting
            /// PKCE: the sign-in page is open in the web authentication session.
            case browser
            /// Device flow: the user confirms userCode on the page at url.
            case deviceCode(userCode: String, url: String, expiresAt: Date?)
            /// Handing the credential to the extension.
            case submitting
            /// The endpoint restarts with the credential; waiting for its status.
            case connecting
            case succeeded
            case failed(String)
        }

        public private(set) var phase: Phase = .idle
        /// The setup key being typed. Cleared as soon as it is submitted.
        public var setupKey = ""

        public var isBusy: Bool {
            switch phase {
            case .starting, .browser, .deviceCode, .submitting, .connecting:
                true
            case .idle, .succeeded, .failed:
                false
            }
        }

        public var isPresentingWebSession: Bool {
            webSession != nil
        }

        @PerceptionIgnored private var login: LoginBox?
        /// Bumped by every new sign-in and by cancel, so a superseded attempt
        /// never changes the phase.
        @PerceptionIgnored private var attempt = 0
        @PerceptionIgnored private var loginTask: Task<Void, Never>?
        @PerceptionIgnored private var webSession: ASWebAuthenticationSession?
        @PerceptionIgnored private let presentationProvider = PresentationAnchorProvider()
        @PerceptionIgnored private var deviceURL: URL?
        @PerceptionIgnored private var connectingSince = Date()
        @PerceptionIgnored private var sawConnecting = false
        @PerceptionIgnored private var lastErrorAtSubmit = ""
        @PerceptionIgnored private var requestNotificationsOnSuccess = false

        /// A NeedsLogin state this long after a restart is the outcome even if
        /// no Connecting state or new error was seen in between.
        private static let connectTimeout: TimeInterval = 45

        // MARK: SSO

        /// Starts an SSO login against the endpoint's management server.
        /// sessionExtend renews the session of a peer that is already
        /// registered.
        public func startSSO(endpoint: NetBirdEndpointData, preferDeviceFlow: Bool, sessionExtend: Bool) {
            cancel()
            let attempt = attempt
            phase = .starting
            let endpointTag = endpoint.endpointTag
            let managementURL = endpoint.managementURL
            loginTask = Task { [weak self] in
                let configPath = await Self.configPath(endpointTag: endpointTag)
                guard let self, self.attempt == attempt else { return }
                await runSSO(attempt: attempt, endpointTag: endpointTag, managementURL: managementURL, preferDeviceFlow: preferDeviceFlow, sessionExtend: sessionExtend, configPath: configPath)
            }
        }

        private func runSSO(attempt: Int, endpointTag: String, managementURL: String, preferDeviceFlow: Bool, sessionExtend: Bool, configPath: String) async {
            var error: NSError?
            guard let newLogin = LibboxNewNetBirdLogin(managementURL, preferDeviceFlow, sessionExtend, "", configPath, &error) else {
                phase = .failed(error?.localizedDescription ?? String(localized: "Unable to start the NetBird sign-in."))
                return
            }
            let login = LoginBox(newLogin)
            self.login = login
            do {
                let info = try await Task.detached { try login.value.start() }.value
                guard self.attempt == attempt else { return }
                guard let url = URL(string: info.url), url.scheme == "https" || url.scheme == "http" else {
                    throw NetBirdLoginError(String(localized: "The identity provider returned an invalid sign-in address."))
                }
                if info.kind == LibboxNetBirdLoginKindDevice {
                    let expiresAt = info.expiresAtUnixMilli > 0 ? Date(timeIntervalSince1970: TimeInterval(info.expiresAtUnixMilli) / 1000) : nil
                    deviceURL = url
                    phase = .deviceCode(userCode: info.userCode, url: info.url, expiresAt: expiresAt)
                    presentWebSession(url, cancelsLoginOnDismiss: false)
                } else {
                    phase = .browser
                    // The redirect lands on the loopback listener in this
                    // process, not on a URL scheme: the session never completes
                    // by itself and is dismissed once Wait returns the token.
                    presentWebSession(url, cancelsLoginOnDismiss: true)
                }
                let token = try await Task.detached {
                    // gomobile returns a nonnull string here, so Swift does
                    // not import Wait as throwing.
                    var error: NSError?
                    let token = login.value.wait(&error)
                    if let error {
                        throw error
                    }
                    return token
                }.value
                guard self.attempt == attempt else { return }
                finishLogin()
                phase = .submitting
                requestNotificationsOnSuccess = true
                try await submit(attempt: attempt) { client in
                    try client.netBirdSubmitJWT(endpointTag, jwtToken: token)
                }
            } catch {
                login.value.close()
                guard self.attempt == attempt else { return }
                finishLogin()
                if Self.isCancellation(error) {
                    phase = .idle
                } else {
                    phase = .failed(error.localizedDescription)
                }
            }
        }

        /// Opens the device flow's verification page again, after the user
        /// closed it.
        public func openVerificationPage() {
            guard case .deviceCode = phase, let deviceURL, webSession == nil else { return }
            presentWebSession(deviceURL, cancelsLoginOnDismiss: false)
        }

        /// Cancels a running sign-in. A credential already handed to the
        /// extension is not taken back.
        public func cancel() {
            attempt += 1
            loginTask?.cancel()
            loginTask = nil
            finishLogin()
            if isBusy, phase != .submitting, phase != .connecting {
                phase = .idle
            }
        }

        /// Ends the running sign-in with an error.
        private func fail(_ message: String) {
            attempt += 1
            loginTask?.cancel()
            loginTask = nil
            finishLogin()
            phase = .failed(message)
        }

        private func finishLogin() {
            let session = webSession
            webSession = nil
            session?.cancel()
            deviceURL = nil
            if let login {
                self.login = nil
                login.value.close()
            }
        }

        private func presentWebSession(_ url: URL, cancelsLoginOnDismiss: Bool) {
            var session: ASWebAuthenticationSession!
            session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { [weak self] _, error in
                Task { @MainActor [weak self] in
                    guard let self, self.webSession === session else { return }
                    self.webSession = nil
                    // Closed by the user. For PKCE that ends the login; the
                    // device flow keeps waiting, since the code can also be
                    // confirmed on another device.
                    if cancelsLoginOnDismiss, let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                        self.cancel()
                    } else if cancelsLoginOnDismiss, let error {
                        self.fail(error.localizedDescription)
                    }
                }
            }
            session.presentationContextProvider = presentationProvider
            session.prefersEphemeralWebBrowserSession = false
            webSession = session
            if !session.start() {
                webSession = nil
                if cancelsLoginOnDismiss {
                    fail(String(localized: "Unable to open the sign-in page."))
                }
            }
        }

        // MARK: Setup key

        /// Registers the endpoint with the setup key typed in setupKey, which is
        /// cleared right away and never stored.
        public func submitSetupKey(endpointTag: String) {
            let key = setupKey.trimmingCharacters(in: .whitespacesAndNewlines)
            setupKey = ""
            guard !key.isEmpty else { return }
            cancel()
            let attempt = attempt
            phase = .submitting
            requestNotificationsOnSuccess = false
            loginTask = Task { [weak self] in
                do {
                    try await self?.submit(attempt: attempt) { client in
                        try client.netBirdSubmitSetupKey(endpointTag, setupKey: key)
                    }
                } catch {
                    guard let self, self.attempt == attempt else { return }
                    self.phase = .failed(error.localizedDescription)
                }
            }
        }

        // MARK: Outcome

        @PerceptionIgnored private var endpointAtSubmit: NetBirdEndpointData?

        /// Set by the view from the status stream before a submission.
        @PerceptionIgnored public var currentEndpoint: NetBirdEndpointData?

        private func submit(attempt: Int, _ operation: @escaping @Sendable (LibboxCommandClient) throws -> Void) async throws {
            endpointAtSubmit = currentEndpoint
            lastErrorAtSubmit = currentEndpoint?.lastError ?? ""
            do {
                try await Task.detached {
                    try operation(CommandTarget.standaloneClient())
                }.value
            } catch {
                if error.localizedDescription.contains("probe command server") {
                    throw NetBirdLoginError(String(localized: "The service is not running. Start it with the profile that has this NetBird endpoint, then sign in again."))
                }
                throw error
            }
            guard self.attempt == attempt else { return }
            if endpointAtSubmit?.isConnected == true {
                // A connected endpoint extends its session in place before the
                // call returns.
                succeed()
            } else {
                // A peer that needs a login restarts its client with the
                // credential; the outcome shows in the status stream.
                sawConnecting = false
                connectingSince = Date()
                phase = .connecting
                if let currentEndpoint {
                    statusChanged(currentEndpoint)
                }
                scheduleConnectTimeoutCheck()
            }
        }

        /// Feeds the endpoint status from the status stream.
        public func statusChanged(_ endpoint: NetBirdEndpointData?) {
            currentEndpoint = endpoint
            guard phase == .connecting, let endpoint else { return }
            switch endpoint.state {
            case LibboxNetBirdStateConnecting:
                sawConnecting = true
            case LibboxNetBirdStateConnected:
                succeed()
            case LibboxNetBirdStateNeedsLogin, LibboxNetBirdStateIdle:
                if sawConnecting || endpoint.lastError != lastErrorAtSubmit || Date().timeIntervalSince(connectingSince) > Self.connectTimeout {
                    phase = .failed(endpoint.lastError.isEmpty ? String(localized: "NetBird did not accept the sign-in.") : endpoint.lastError)
                }
            default:
                break
            }
        }

        private func scheduleConnectTimeoutCheck() {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((Self.connectTimeout + 1) * 1_000_000_000))
                guard let self, self.phase == .connecting else { return }
                self.statusChanged(self.currentEndpoint)
            }
        }

        private func succeed() {
            phase = .succeeded
            if requestNotificationsOnSuccess {
                requestNotificationsOnSuccess = false
                // The expiry warning needs notification permission; ask once,
                // right after the first SSO sign-in, when it is clear why.
                Task {
                    await NetBirdSessionExpiryNotifier.requestAuthorizationIfNeeded()
                }
            }
        }

        // MARK: Helpers

        private static func isCancellation(_ error: Error) -> Bool {
            if error is CancellationError {
                return true
            }
            return error.localizedDescription.contains(LibboxNetBirdLoginErrorCancelled)
        }

        /// The App Group path of the endpoint's NetBird config file, read by the
        /// login for the peer's WireGuard key and mTLS certificate. Empty when
        /// it cannot be determined: the login then uses a throwaway key.
        private nonisolated static func configPath(endpointTag: String) async -> String {
            if CommandTarget.isRemote {
                return ""
            }
            do {
                let profileID = await SharedPreferences.selectedProfileID.get()
                guard let profile = try await ProfileManager.get(profileID), profile.type != .icloud else {
                    return ""
                }
                let content = try await profile.readAsync()
                guard let path = OverlayEndpoints.netBirdConfigPath(endpointTag: endpointTag, in: content, baseDirectory: FilePath.sharedDirectory),
                      FileManager.default.isReadableFile(atPath: path)
                else {
                    return ""
                }
                return path
            } catch {
                return ""
            }
        }
    }

    /// Holds the gomobile login object across the background calls.
    private final class LoginBox: @unchecked Sendable {
        let value: LibboxNetBirdLogin

        init(_ value: LibboxNetBirdLogin) {
            self.value = value
        }
    }

    private struct NetBirdLoginError: LocalizedError {
        let message: String

        init(_ message: String) {
            self.message = message
        }

        var errorDescription: String? {
            message
        }
    }

    private final class PresentationAnchorProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
            let windows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
            return windows.first(where: \.isKeyWindow) ?? windows.first ?? ASPresentationAnchor()
        }
    }
#endif
