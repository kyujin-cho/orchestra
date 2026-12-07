import Foundation
import os

/// Shared definitions for the device memory and handoff diagnostics
/// (orchestra#22). The Network Extension appends samples and events to
/// `memory*.jsonl`; the app appends handoff probe results to `probe*.jsonl`.
/// Each process writes only its own files, so no cross-process locking is
/// needed. `scripts/analyze-memory.py` reads the exported, merged JSONL.
public enum MemoryDiagnostics {
    /// Fixed os_log subsystem and category, independent of the bundle ID, so
    /// `log collect` / Console filters stay the same across builds:
    /// `log show --predicate 'subsystem == "dev.bluehouse.orchestra.diagnostics"'`.
    public static let logSubsystem = "dev.bluehouse.orchestra.diagnostics"
    public static let logCategory = "memory"
    public static let logger = Logger(subsystem: logSubsystem, category: logCategory)

    /// Format version of the JSONL records.
    public static let formatVersion = 1

    /// Sampling interval while recording is enabled.
    public static let sampleInterval: TimeInterval = 10
    /// Heartbeat-only interval while recording is disabled: keeps unclean
    /// exit detection working without writing samples.
    public static let heartbeatInterval: TimeInterval = 60
    /// After a network path change or wake, sample this often for
    /// `fastSamplingDuration`, so endpoint recovery shows up in the data.
    public static let fastSampleInterval: TimeInterval = 1
    public static let fastSamplingDuration: TimeInterval = 60

    /// A JSONL file is rotated when it reaches this size; `maxRotatedFiles`
    /// older files are kept (memory: 2 MiB x 5 = ~3 days at 10 s).
    public static let maxFileSize: UInt64 = 2 * 1024 * 1024
    public static let maxRotatedMemoryFiles = 4
    public static let maxRotatedProbeFiles = 2

    public static var directory: URL {
        FilePath.sharedDirectory.appendingPathComponent("Diagnostics", isDirectory: true)
    }

    public static var memoryFile: URL {
        directory.appendingPathComponent("memory.jsonl")
    }

    public static var probeFile: URL {
        directory.appendingPathComponent("probe.jsonl")
    }

    public static var heartbeatFile: URL {
        directory.appendingPathComponent("heartbeat.json")
    }

    /// Darwin notification the app posts to ask the extension for an
    /// immediate sample.
    public static var sampleNowNotification: String {
        "\(FilePath.groupName).diagnostics.sample"
    }

    /// Darwin notification the app posts after changing the recording
    /// preference.
    public static var settingsChangedNotification: String {
        "\(FilePath.groupName).diagnostics.settings"
    }

    public static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }

    /// Current file followed by its rotations, oldest first.
    public static func files(base: URL, maxRotated: Int) -> [URL] {
        var result: [URL] = []
        for index in stride(from: maxRotated, through: 1, by: -1) {
            let url = rotatedURL(base, index)
            if FileManager.default.fileExists(atPath: url.path) {
                result.append(url)
            }
        }
        if FileManager.default.fileExists(atPath: base.path) {
            result.append(base)
        }
        return result
    }

    static func rotatedURL(_ base: URL, _ index: Int) -> URL {
        let name = base.deletingPathExtension().lastPathComponent
        return base.deletingLastPathComponent().appendingPathComponent("\(name).\(index).\(base.pathExtension)")
    }

    public static func machineIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { buffer in
            String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    public static func nowMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}

public struct MemoryDiagnosticsEndpoint: Codable, Hashable, Sendable {
    public var tag: String
    public var type: String
    public var state: String
    public var connected: Bool
    public var detail: String?

    public init(tag: String, type: String, state: String, connected: Bool, detail: String?) {
        self.tag = tag
        self.type = type
        self.state = state
        self.connected = connected
        self.detail = detail
    }
}

/// One JSONL line. `kind` is "sample", "event", "probe" or "meta"; unused
/// fields are omitted. Sizes are bytes, `t` is Unix time in milliseconds.
public struct MemoryDiagnosticsRecord: Codable, Sendable {
    public var v: Int = MemoryDiagnostics.formatVersion
    public var kind: String
    public var t: Int64
    public var pid: Int32?

    // sample
    public var footprint: UInt64?
    public var peakFootprint: UInt64?
    public var available: UInt64?
    public var heapInUse: Int64?
    public var heapLive: Int64?
    public var heapGoal: Int64?
    public var goTotal: Int64?
    public var stacks: Int64?
    public var gcCycles: Int64?
    public var memoryLimit: Int64?
    public var gcPercent: Int32?
    public var goroutines: Int32?
    public var fast: Bool?
    public var endpoints: [MemoryDiagnosticsEndpoint]?

    // event
    public var event: String?
    public var detail: String?
    /// unclean_exit: the previous process's last heartbeat.
    public var lastT: Int64?
    public var lastFootprint: UInt64?
    public var lastPeakFootprint: UInt64?
    public var lastAvailable: UInt64?
    public var suspect: String?

    // probe
    public var target: String?
    public var ok: Bool?
    public var ms: Int?
    public var error: String?

    // meta
    public var device: String?
    public var os: String?
    public var app: String?

    public init(kind: String, t: Int64 = MemoryDiagnostics.nowMilliseconds()) {
        self.kind = kind
        self.t = t
    }

    public static func event(_ name: String, detail: String? = nil) -> MemoryDiagnosticsRecord {
        var record = MemoryDiagnosticsRecord(kind: "event")
        record.pid = getpid()
        record.event = name
        record.detail = detail
        return record
    }
}

/// The extension's heartbeat: rewritten on every tick, marked clean on a
/// normal stop. Found unclean at the next start, it means the previous
/// process died without stopTunnel: jetsam, a crash, or a kill.
public struct MemoryDiagnosticsHeartbeat: Codable, Sendable {
    public var pid: Int32
    public var startedAt: Int64
    public var t: Int64
    public var footprint: UInt64
    public var peakFootprint: UInt64
    public var available: UInt64
    public var appVersion: String
    public var clean: Bool

    public init(pid: Int32, startedAt: Int64, t: Int64, footprint: UInt64, peakFootprint: UInt64, available: UInt64, appVersion: String, clean: Bool) {
        self.pid = pid
        self.startedAt = startedAt
        self.t = t
        self.footprint = footprint
        self.peakFootprint = peakFootprint
        self.available = available
        self.appVersion = appVersion
        self.clean = clean
    }
}

/// Appends JSONL records to a file and rotates it by size. Not thread-safe:
/// use from one serial queue (hence unchecked).
public final class MemoryDiagnosticsWriter: @unchecked Sendable {
    private let base: URL
    private let maxRotated: Int
    private var handle: FileHandle?
    private var size: UInt64 = 0
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    public init(base: URL, maxRotated: Int) {
        self.base = base
        self.maxRotated = maxRotated
    }

    public func append(_ record: MemoryDiagnosticsRecord) {
        do {
            var data = try encoder.encode(record)
            data.append(0x0A)
            try openIfNeeded()
            if size > 0, size + UInt64(data.count) > MemoryDiagnostics.maxFileSize {
                try rotate()
                try openIfNeeded()
            }
            try handle?.write(contentsOf: data)
            size += UInt64(data.count)
        } catch {
            MemoryDiagnostics.logger.error("write diagnostics record: \(error.localizedDescription, privacy: .public)")
            close()
        }
    }

    public func close() {
        try? handle?.close()
        handle = nil
    }

    private func openIfNeeded() throws {
        if handle != nil {
            // The app's Clear removes the files; reopen instead of writing
            // to an unlinked inode.
            if FileManager.default.fileExists(atPath: base.path) {
                return
            }
            close()
        }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: base.path) {
            fileManager.createFile(atPath: base.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: base)
        size = try handle.seekToEnd()
        self.handle = handle
    }

    private func rotate() throws {
        close()
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: MemoryDiagnostics.rotatedURL(base, maxRotated))
        if maxRotated > 1 {
            for index in stride(from: maxRotated - 1, through: 1, by: -1) {
                let source = MemoryDiagnostics.rotatedURL(base, index)
                if fileManager.fileExists(atPath: source.path) {
                    try fileManager.moveItem(at: source, to: MemoryDiagnostics.rotatedURL(base, index + 1))
                }
            }
        }
        try fileManager.moveItem(at: base, to: MemoryDiagnostics.rotatedURL(base, 1))
        size = 0
    }
}
