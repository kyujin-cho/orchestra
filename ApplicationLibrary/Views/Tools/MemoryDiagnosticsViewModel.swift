#if os(iOS)
    import Foundation
    import Library
    import Perception
    import UIKit

    public struct MemoryDiagnosticsPoint: Identifiable, Hashable, Sendable {
        public var id: Int64 {
            t
        }

        public let t: Int64
        public let footprint: UInt64
        public let available: UInt64

        public var date: Date {
            Date(timeIntervalSince1970: TimeInterval(t) / 1000)
        }
    }

    public struct MemoryDiagnosticsEventItem: Identifiable, Hashable, Sendable {
        public let id: Int
        public let t: Int64
        public let name: String
        public let detail: String

        public var date: Date {
            Date(timeIntervalSince1970: TimeInterval(t) / 1000)
        }
    }

    public struct MemoryDiagnosticsSummary: Sendable {
        public var sampleCount = 0
        public var firstT: Int64 = 0
        public var lastT: Int64 = 0
        public var latest: MemoryDiagnosticsRecord?
        public var peakFootprint: UInt64 = 0
        /// Median footprint over the last 15 minutes of samples.
        public var steadyFootprint: UInt64 = 0
        public var minAvailable: UInt64 = 0
        public var uncleanExits = 0
        public var suspectedJetsams = 0
    }

    /// Reads the diagnostics files for Tools > Memory (orchestra#22). Parsing
    /// runs off the main actor; the chart keeps the last 6 hours of samples.
    @MainActor
    @Perceptible
    public final class MemoryDiagnosticsViewModel: BaseViewModel {
        public var isParsing = false
        public var enabled = Variant.inDebug
        public var summary = MemoryDiagnosticsSummary()
        public var points: [MemoryDiagnosticsPoint] = []
        public var events: [MemoryDiagnosticsEventItem] = []

        private nonisolated static let chartWindow: Int64 = 6 * 3600 * 1000
        private nonisolated static let steadyWindow: Int64 = 15 * 60 * 1000
        private nonisolated static let maxEvents = 50

        public func loadPreferences() async {
            enabled = await SharedPreferences.memoryDiagnosticsEnabled.get()
        }

        public func setEnabled(_ newValue: Bool) async {
            await SharedPreferences.memoryDiagnosticsEnabled.set(newValue)
            MemoryDiagnostics.post(MemoryDiagnostics.settingsChangedNotification)
        }

        public func reload() async {
            isParsing = true
            let result = await Task.detached(priority: .userInitiated) {
                Self.parse()
            }.value
            summary = result.0
            points = result.1
            events = result.2
            isParsing = false
        }

        public func sampleNow() async {
            MemoryDiagnostics.post(MemoryDiagnostics.sampleNowNotification)
            try? await Task.sleep(nanoseconds: 700 * NSEC_PER_MSEC)
            await reload()
        }

        public func clear() async {
            await Task.detached {
                let fileManager = FileManager.default
                for url in MemoryDiagnostics.files(base: MemoryDiagnostics.memoryFile, maxRotated: MemoryDiagnostics.maxRotatedMemoryFiles)
                    + MemoryDiagnostics.files(base: MemoryDiagnostics.probeFile, maxRotated: MemoryDiagnostics.maxRotatedProbeFiles)
                {
                    try? fileManager.removeItem(at: url)
                }
            }.value
            await reload()
        }

        /// Writes one JSONL file: a meta line, then every memory and probe
        /// record in time order. scripts/analyze-memory.py reads it.
        public func export() async throws -> URL {
            let meta = await Self.metaRecord()
            return try await Task.detached(priority: .userInitiated) {
                var lines: [(Int64, Data)] = []
                for url in Self.allFiles() {
                    guard let data = try? Data(contentsOf: url) else { continue }
                    for line in data.split(separator: 0x0A) where !line.isEmpty {
                        let t = (try? JSONDecoder().decode(TimeOnly.self, from: line))?.t ?? 0
                        lines.append((t, Data(line)))
                    }
                }
                lines.sort { $0.0 < $1.0 }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("orchestra-diagnostics-\(formatter.string(from: Date())).jsonl")
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                var output = try encoder.encode(meta)
                output.append(0x0A)
                for (_, line) in lines {
                    output.append(line)
                    output.append(0x0A)
                }
                try output.write(to: url, options: .atomic)
                return url
            }.value
        }

        private struct TimeOnly: Decodable {
            let t: Int64
        }

        private static func metaRecord() async -> MemoryDiagnosticsRecord {
            var meta = MemoryDiagnosticsRecord(kind: "meta")
            meta.device = MemoryDiagnostics.machineIdentifier()
            meta.os = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
            meta.app = "\(Bundle.main.version) (\(Bundle.main.versionNumber))"
            return meta
        }

        private nonisolated static func allFiles() -> [URL] {
            MemoryDiagnostics.files(base: MemoryDiagnostics.memoryFile, maxRotated: MemoryDiagnostics.maxRotatedMemoryFiles)
                + MemoryDiagnostics.files(base: MemoryDiagnostics.probeFile, maxRotated: MemoryDiagnostics.maxRotatedProbeFiles)
        }

        private nonisolated static func parse() -> (MemoryDiagnosticsSummary, [MemoryDiagnosticsPoint], [MemoryDiagnosticsEventItem]) {
            var summary = MemoryDiagnosticsSummary()
            var samples: [MemoryDiagnosticsPoint] = []
            var events: [MemoryDiagnosticsEventItem] = []
            let decoder = JSONDecoder()
            for url in MemoryDiagnostics.files(base: MemoryDiagnostics.memoryFile, maxRotated: MemoryDiagnostics.maxRotatedMemoryFiles) {
                guard let data = try? Data(contentsOf: url) else { continue }
                for line in data.split(separator: 0x0A) where !line.isEmpty {
                    guard let record = try? decoder.decode(MemoryDiagnosticsRecord.self, from: line) else { continue }
                    switch record.kind {
                    case "sample":
                        let footprint = record.footprint ?? 0
                        let available = record.available ?? 0
                        samples.append(MemoryDiagnosticsPoint(t: record.t, footprint: footprint, available: available))
                        summary.peakFootprint = max(summary.peakFootprint, footprint, record.peakFootprint ?? 0)
                        if available > 0 {
                            summary.minAvailable = summary.minAvailable == 0 ? available : min(summary.minAvailable, available)
                        }
                        if summary.firstT == 0 {
                            summary.firstT = record.t
                        }
                        summary.lastT = record.t
                        summary.latest = record
                    case "event":
                        let name = record.event ?? ""
                        var detail = record.detail ?? ""
                        if name == "unclean_exit" {
                            summary.uncleanExits += 1
                            if record.suspect == "jetsam_memory" {
                                summary.suspectedJetsams += 1
                            }
                            detail = String(format: "suspect %@, last footprint %.1f MiB, peak %.1f MiB", record.suspect ?? "?", Double(record.lastFootprint ?? 0) / 1_048_576, Double(record.lastPeakFootprint ?? 0) / 1_048_576)
                        }
                        events.append(MemoryDiagnosticsEventItem(id: events.count, t: record.t, name: name, detail: detail))
                    default:
                        break
                    }
                }
            }
            summary.sampleCount = samples.count
            if let last = samples.last {
                let recent = samples.filter { $0.t >= last.t - steadyWindow }.map(\.footprint).sorted()
                if !recent.isEmpty {
                    summary.steadyFootprint = recent[recent.count / 2]
                }
                let chartStart = last.t - chartWindow
                samples = samples.filter { $0.t >= chartStart }
            }
            if samples.count > 2000 {
                let stride = samples.count / 2000 + 1
                samples = samples.enumerated().compactMap { $0.offset % stride == 0 ? $0.element : nil }
            }
            events = Array(events.suffix(maxEvents).reversed())
            return (summary, samples, events)
        }
    }
#endif
