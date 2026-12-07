#if os(iOS)
    import Foundation
    import Libbox
    import UserNotifications

    /// Schedules a local notification ahead of a NetBird SSO session deadline
    /// (orchestra#23). The deadline is management's sessionExpiresAt, which
    /// follows the server's peer login expiration setting: nothing here assumes
    /// a session length.
    @MainActor
    public enum NetBirdSessionExpiryNotifier {
        private static let identifierPrefix = "netbird-session-expiry:"
        private static let expiresAtKey = "NETBIRD_SESSION_EXPIRES_AT"
        /// Warn this long before the deadline at most...
        private nonisolated static let maximumLeadTime: TimeInterval = 60 * 60
        /// ...or after this share of the remaining session, when that is sooner.
        private nonisolated static let leadFraction = 0.1

        /// Last applied deadline per notification identifier, 0 once cancelled,
        /// so the frequent status updates touch the notification center only
        /// when something changed.
        private static var applied: [String: Int64] = [:]

        /// When to warn about a session that ends at expiresAt: an hour before,
        /// or after 90 % of the remaining time when the session ends sooner.
        /// Nil once the session has ended.
        public nonisolated static func warningDate(expiresAt: Date, now: Date = Date()) -> Date? {
            let remaining = expiresAt.timeIntervalSince(now)
            guard remaining > 0 else { return nil }
            return expiresAt.addingTimeInterval(-min(maximumLeadTime, remaining * leadFraction))
        }

        /// Applies the netbird endpoint states from the status stream. A
        /// connected endpoint with a deadline gets a warning, replaced when the
        /// deadline changes; one without a deadline (a setup-key peer, or an
        /// account without login expiration) has none. NeedsLogin removes the
        /// warning: the extension's "needs login" notification takes over.
        /// Other states and endpoints missing from the stream keep what is
        /// scheduled, because a stopped service does not stop the server-side
        /// clock.
        public static func update(_ endpoints: [NetBirdEndpointData]) {
            for endpoint in endpoints {
                let identifier = identifierPrefix + endpoint.endpointTag
                switch endpoint.state {
                case LibboxNetBirdStateConnected:
                    if let expiry = endpoint.sessionExpiryDate, expiry > Date() {
                        schedule(identifier: identifier, endpointTag: endpoint.endpointTag, expiresAt: endpoint.sessionExpiresAt)
                    } else {
                        cancel(identifier: identifier)
                    }
                case LibboxNetBirdStateNeedsLogin:
                    cancel(identifier: identifier)
                default:
                    continue
                }
            }
        }

        /// Asks for notification permission when the user has never been
        /// asked. A denial is final here: the user can change it in Settings.
        public static func requestAuthorizationIfNeeded() async {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }

        /// The deep link of the warning: the login screen, renewing the session.
        public nonisolated static func reauthenticationURL(endpointTag: String) -> String {
            var components = URLComponents(string: LibboxNetBirdLoginURLBase)!
            components.queryItems = [
                URLQueryItem(name: "tag", value: endpointTag),
                URLQueryItem(name: "reauth", value: "1"),
            ]
            return components.string ?? LibboxNetBirdLoginURLBase
        }

        private static func schedule(identifier: String, endpointTag: String, expiresAt: Int64) {
            guard applied[identifier] != expiresAt else { return }
            applied[identifier] = expiresAt
            let expiry = Date(timeIntervalSince1970: TimeInterval(expiresAt) / 1000)
            Task {
                let center = UNUserNotificationCenter.current()
                // Keep a warning already scheduled or shown for this deadline,
                // for example by an earlier run of the app: rescheduling would
                // move it, or show it twice.
                let pending = await center.pendingNotificationRequests().map(\.content)
                let delivered = await center.deliveredNotifications().map(\.request.content)
                let existing = (pending + delivered).contains { content in
                    (content.userInfo[expiresAtKey] as? NSNumber)?.int64Value == expiresAt && content.threadIdentifier == identifier
                }
                if existing {
                    return
                }
                guard let warningDate = warningDate(expiresAt: expiry) else { return }
                let content = UNMutableNotificationContent()
                content.title = String(localized: "NetBird sign-in expires soon")
                let deadline = expiry.formatted(date: .omitted, time: .shortened)
                content.body = String(localized: "The NetBird session of \(endpointTag) ends at \(deadline). Sign in again to stay connected.")
                content.threadIdentifier = identifier
                content.userInfo = [
                    "OPEN_URL": reauthenticationURL(endpointTag: endpointTag),
                    expiresAtKey: NSNumber(value: expiresAt),
                ]
                content.interruptionLevel = .active
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, warningDate.timeIntervalSinceNow), repeats: false)
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
                do {
                    try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
                } catch {
                    // Not authorized: the status view still shows the deadline.
                    NSLog("schedule NetBird session expiry notification: \(error.localizedDescription)")
                }
            }
        }

        private static func cancel(identifier: String) {
            guard applied[identifier] != 0 else { return }
            applied[identifier] = 0
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        }
    }
#endif
