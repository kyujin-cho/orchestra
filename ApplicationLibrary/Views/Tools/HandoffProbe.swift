#if os(iOS)
    import Foundation
    import Library
    import Perception

    /// Times overlay recovery after a Wi-Fi/cellular handoff or sleep/wake
    /// (orchestra#22). While running, it sends one HTTP GET per second to each
    /// target (one per overlay) through the tunnel and appends every result to
    /// probe.jsonl. A TCP connect alone proves nothing here: the tunnel's
    /// stack accepts the handshake locally before the overlay dials, so a
    /// target only counts as reachable when an HTTP response arrives.
    @MainActor
    @Perceptible
    public final class HandoffProbe {
        public struct Target: Identifiable, Hashable {
            public var id: String {
                label
            }

            public let label: String
            public var url: String
        }

        public struct TargetStatus: Hashable {
            public var ok: Bool
            public var milliseconds: Int
            public var error: String?
            public var since: Date
        }

        public static let labels = ["nb", "ts", "wg"]

        public var targets: [Target] = HandoffProbe.labels.map { Target(label: $0, url: "") }
        public private(set) var isRunning = false
        public private(set) var statuses: [String: TargetStatus] = [:]
        /// Start of the current outage: the first failure while every target
        /// was reachable.
        public private(set) var outageStartedAt: Date?
        /// Recovery time of the last outage, in seconds.
        public private(set) var lastRecovery: TimeInterval?

        @PerceptionIgnored private var timer: Timer?
        @PerceptionIgnored private var inFlight: Set<String> = []
        @PerceptionIgnored private let writeQueue = DispatchQueue(label: "dev.bluehouse.orchestra.handoff-probe", qos: .utility)
        @PerceptionIgnored private let writer = MemoryDiagnosticsWriter(base: MemoryDiagnostics.probeFile, maxRotated: MemoryDiagnostics.maxRotatedProbeFiles)
        @PerceptionIgnored private let session: URLSession = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 2
            configuration.timeoutIntervalForResource = 3
            configuration.waitsForConnectivity = false
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            configuration.httpMaximumConnectionsPerHost = 1
            return URLSession(configuration: configuration)
        }()

        public init() {}

        public func load() async {
            let saved = await SharedPreferences.handoffProbeTargets.get()
            var urls: [String: String] = [:]
            for line in saved {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    urls[String(parts[0])] = String(parts[1])
                }
            }
            targets = Self.labels.map { Target(label: $0, url: urls[$0] ?? "") }
        }

        public func save() async {
            await SharedPreferences.handoffProbeTargets.set(targets.filter { !$0.url.isEmpty }.map { "\($0.label)=\($0.url)" })
        }

        private var activeTargets: [(String, URL)] {
            targets.compactMap { target in
                let trimmed = target.url.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme != nil else { return nil }
                return (target.label, url)
            }
        }

        public var canStart: Bool {
            !activeTargets.isEmpty
        }

        public func start() {
            guard !isRunning, canStart else { return }
            isRunning = true
            statuses = [:]
            outageStartedAt = nil
            lastRecovery = nil
            let summary = activeTargets.map { "\($0.0)=\($0.1.absoluteString)" }.joined(separator: " ")
            write(.event("probe_start", detail: summary))
            Task { await save() }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            tick()
        }

        public func stop() {
            guard isRunning else { return }
            timer?.invalidate()
            timer = nil
            isRunning = false
            write(.event("probe_stop"))
        }

        /// Records app lifecycle changes: sleep/wake shows up as the app going
        /// to the background and back while the probe runs.
        public func recordLifecycle(_ name: String) {
            guard isRunning else { return }
            write(.event(name))
        }

        private func tick() {
            for (label, url) in activeTargets where !inFlight.contains(label) {
                inFlight.insert(label)
                var request = URLRequest(url: url)
                // A fresh connection every time: a kept-alive connection from
                // before a handoff would hide (or fake) the recovery.
                request.setValue("close", forHTTPHeaderField: "Connection")
                let started = Date()
                Task { [weak self, session] in
                    var errorDescription: String?
                    do {
                        _ = try await session.data(for: request)
                    } catch {
                        errorDescription = Self.shortError(error)
                    }
                    let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
                    self?.finish(label: label, ok: errorDescription == nil, milliseconds: milliseconds, error: errorDescription)
                }
            }
        }

        private func finish(label: String, ok: Bool, milliseconds: Int, error: String?) {
            inFlight.remove(label)
            guard isRunning else { return }
            var record = MemoryDiagnosticsRecord(kind: "probe")
            record.pid = getpid()
            record.target = label
            record.ok = ok
            record.ms = milliseconds
            record.error = error
            write(record)
            let now = Date()
            let previous = statuses[label]
            statuses[label] = TargetStatus(ok: ok, milliseconds: milliseconds, error: error, since: previous?.ok == ok ? previous!.since : now)
            if !ok, outageStartedAt == nil {
                outageStartedAt = now
            } else if let outageStartedAt, activeTargets.allSatisfy({ statuses[$0.0]?.ok == true }) {
                let recovery = now.timeIntervalSince(outageStartedAt)
                lastRecovery = recovery
                self.outageStartedAt = nil
                write(.event("probe_recovered", detail: String(format: "%.1f s", recovery)))
                MemoryDiagnostics.logger.notice("handoff probe recovered after \(recovery, privacy: .public) s")
            }
        }

        private nonisolated static func shortError(_ error: Error) -> String {
            if let urlError = error as? URLError {
                return "URLError \(urlError.code.rawValue)"
            }
            return String(describing: error).prefix(80).description
        }

        private func write(_ record: MemoryDiagnosticsRecord) {
            writeQueue.async { [writer] in
                writer.append(record)
            }
        }
    }
#endif
