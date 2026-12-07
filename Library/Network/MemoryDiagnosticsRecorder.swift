#if os(iOS)
    import Darwin
    import Foundation
    @preconcurrency import Libbox
    import os

    /// Samples the Network Extension's memory and endpoint state (orchestra#22).
    ///
    /// Every tick it rewrites the heartbeat file. While recording is enabled
    /// (SharedPreferences.memoryDiagnosticsEnabled, on by default in Debug) it
    /// also appends a sample to memory.jsonl and logs it through os_log. Ticks
    /// run every 10 s, every 1 s for a minute after a network path change or a
    /// wake, and every 60 s while recording is off. All work runs on one
    /// utility queue and costs a few task_info / runtime-metrics reads and one
    /// small file write per tick.
    final class MemoryDiagnosticsRecorder: @unchecked Sendable {
        private let queue = DispatchQueue(label: "dev.bluehouse.orchestra.memory-diagnostics", qos: .utility)
        private let writer = MemoryDiagnosticsWriter(base: MemoryDiagnostics.memoryFile, maxRotated: MemoryDiagnostics.maxRotatedMemoryFiles)
        private let heartbeatEncoder = JSONEncoder()
        private let pid = getpid()
        private let startedAt = MemoryDiagnostics.nowMilliseconds()
        private let appVersion = "\(Bundle.application.version) (\(Bundle.application.versionNumber))"

        private var timer: DispatchSourceTimer?
        private var commandServer: LibboxCommandServer?
        private var enabled = false
        private var fastUntil: Date?
        private var currentInterval: TimeInterval = 0
        private var peakFootprint: UInt64 = 0
        private var observersInstalled = false

        deinit {
            timer?.cancel()
            if observersInstalled {
                CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
            }
        }

        /// Checks the previous process's heartbeat. Call first thing in
        /// startTunnel, before libbox replaces the previous crash log.
        func detectPreviousExit() {
            queue.sync {
                let url = MemoryDiagnostics.heartbeatFile
                guard let data = try? Data(contentsOf: url),
                      let previous = try? JSONDecoder().decode(MemoryDiagnosticsHeartbeat.self, from: data),
                      !previous.clean
                else {
                    return
                }
                var record = MemoryDiagnosticsRecord.event("unclean_exit")
                record.lastT = previous.t
                record.lastFootprint = previous.footprint
                record.lastPeakFootprint = previous.peakFootprint
                record.lastAvailable = previous.available
                record.suspect = Self.classify(previous, appVersion: appVersion)
                record.detail = "previous pid \(previous.pid) started \(previous.startedAt), app \(previous.appVersion)"
                writer.append(record)
                MemoryDiagnostics.logger.error("previous extension exited uncleanly: suspect=\(record.suspect ?? "", privacy: .public) last_footprint=\(previous.footprint, privacy: .public) peak=\(previous.peakFootprint, privacy: .public) available=\(previous.available, privacy: .public) last_t=\(previous.t, privacy: .public)")
            }
        }

        private static func classify(_ previous: MemoryDiagnosticsHeartbeat, appVersion: String) -> String {
            if previous.appVersion != appVersion {
                // Installing a new build kills the running extension.
                return "upgrade"
            }
            let margin: UInt64 = 6 * 1024 * 1024
            if previous.available > 0, previous.available < margin {
                return "jetsam_memory"
            }
            let crashLog = FilePath.workingDirectory.appendingPathComponent("CrashReport-NetworkExtension.log")
            if let attributes = try? FileManager.default.attributesOfItem(atPath: crashLog.path),
               let size = attributes[.size] as? UInt64, size > 0,
               let modified = attributes[.modificationDate] as? Date,
               Int64(modified.timeIntervalSince1970 * 1000) >= previous.t
            {
                return "go_crash"
            }
            return "unknown"
        }

        func start(commandServer: LibboxCommandServer?) async {
            let enabled = await SharedPreferences.memoryDiagnosticsEnabled.get()
            queue.async { [self] in
                self.commandServer = commandServer
                self.enabled = enabled
                installObserversLocked()
                writer.append(.event("start", detail: "recording \(enabled ? "on" : "off"), app \(appVersion)"))
                tickLocked()
            }
        }

        func stop(reason: String) {
            queue.sync {
                timer?.cancel()
                timer = nil
                writer.append(.event("stop", detail: reason))
                writeHeartbeatLocked(footprint: Self.footprint().current, available: Self.availableMemory(), clean: true)
                writer.close()
                commandServer = nil
            }
        }

        func recordEvent(_ name: String, detail: String? = nil, fastSampling: Bool = false) {
            queue.async { [self] in
                writer.append(.event(name, detail: detail))
                MemoryDiagnostics.logger.notice("event \(name, privacy: .public) \(detail ?? "", privacy: .public)")
                if fastSampling {
                    fastUntil = Date().addingTimeInterval(MemoryDiagnostics.fastSamplingDuration)
                }
                if timer != nil {
                    tickLocked()
                }
            }
        }

        private func installObserversLocked() {
            if observersInstalled {
                return
            }
            observersInstalled = true
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            let observer = Unmanaged.passUnretained(self).toOpaque()
            CFNotificationCenterAddObserver(center, observer, { _, observer, _, _, _ in
                guard let observer else { return }
                let recorder = Unmanaged<MemoryDiagnosticsRecorder>.fromOpaque(observer).takeUnretainedValue()
                recorder.queue.async {
                    if recorder.timer != nil {
                        recorder.tickLocked(onDemand: true)
                    }
                }
            }, MemoryDiagnostics.sampleNowNotification as CFString, nil, .deliverImmediately)
            CFNotificationCenterAddObserver(center, observer, { _, observer, _, _, _ in
                guard let observer else { return }
                let recorder = Unmanaged<MemoryDiagnosticsRecorder>.fromOpaque(observer).takeUnretainedValue()
                Task {
                    let enabled = await SharedPreferences.memoryDiagnosticsEnabled.get()
                    recorder.queue.async {
                        guard recorder.enabled != enabled else { return }
                        recorder.enabled = enabled
                        recorder.writer.append(.event("recording", detail: enabled ? "on" : "off"))
                        if recorder.timer != nil {
                            recorder.tickLocked()
                        }
                    }
                }
            }, MemoryDiagnostics.settingsChangedNotification as CFString, nil, .deliverImmediately)
        }

        private func tickLocked(onDemand: Bool = false) {
            let (footprint, ledgerPeak) = Self.footprint()
            let available = Self.availableMemory()
            peakFootprint = max(peakFootprint, footprint, ledgerPeak)
            writeHeartbeatLocked(footprint: footprint, available: available, clean: false)
            let fast = fastUntil.map { $0 > Date() } ?? false
            if enabled || onDemand {
                var record = MemoryDiagnosticsRecord(kind: "sample")
                record.pid = pid
                record.footprint = footprint
                record.peakFootprint = peakFootprint
                record.available = available
                let stats = LibboxReadRuntimeMemoryStats()
                if let stats {
                    record.heapInUse = stats.heapInUse
                    record.heapLive = stats.heapLive
                    record.heapGoal = stats.heapGoal
                    record.goTotal = stats.goTotal
                    record.stacks = stats.stacks
                    record.gcCycles = stats.gcCycles
                    record.memoryLimit = stats.memoryLimit
                    record.gcPercent = stats.gcPercent
                    record.goroutines = stats.goroutines
                }
                if fast {
                    record.fast = true
                }
                record.endpoints = endpointStates()
                writer.append(record)
                let endpointSummary = (record.endpoints ?? []).map { "\($0.tag)=\($0.state)\($0.connected ? "+" : "-")" }.joined(separator: ",")
                MemoryDiagnostics.logger.notice("sample footprint=\(footprint, privacy: .public) peak=\(self.peakFootprint, privacy: .public) available=\(available, privacy: .public) heap=\(stats?.heapInUse ?? 0, privacy: .public) gc=\(stats?.gcCycles ?? 0, privacy: .public) gomemlimit=\(stats?.memoryLimit ?? 0, privacy: .public) gogc=\(stats?.gcPercent ?? 0, privacy: .public) goroutines=\(stats?.goroutines ?? 0, privacy: .public) endpoints=\(endpointSummary, privacy: .public)")
            }
            if onDemand {
                return
            }
            let interval: TimeInterval
            if fast {
                interval = MemoryDiagnostics.fastSampleInterval
            } else if enabled {
                interval = MemoryDiagnostics.sampleInterval
            } else {
                interval = MemoryDiagnostics.heartbeatInterval
            }
            scheduleLocked(interval)
        }

        private func scheduleLocked(_ interval: TimeInterval) {
            if timer != nil, interval == currentInterval {
                return
            }
            timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 100)))
            timer.setEventHandler { [weak self] in
                self?.tickLocked()
            }
            timer.resume()
            self.timer = timer
            currentInterval = interval
        }

        private func endpointStates() -> [MemoryDiagnosticsEndpoint]? {
            guard let commandServer, let iterator = commandServer.endpointDiagnostics() else {
                return nil
            }
            var result: [MemoryDiagnosticsEndpoint] = []
            while iterator.hasNext() {
                guard let endpoint = iterator.next() else { break }
                result.append(MemoryDiagnosticsEndpoint(
                    tag: endpoint.tag,
                    type: endpoint.type,
                    state: endpoint.state,
                    connected: endpoint.connected,
                    detail: endpoint.detail.isEmpty ? nil : endpoint.detail
                ))
            }
            return result
        }

        private func writeHeartbeatLocked(footprint: UInt64, available: UInt64, clean: Bool) {
            let heartbeat = MemoryDiagnosticsHeartbeat(
                pid: pid,
                startedAt: startedAt,
                t: MemoryDiagnostics.nowMilliseconds(),
                footprint: footprint,
                peakFootprint: peakFootprint,
                available: available,
                appVersion: appVersion,
                clean: clean
            )
            do {
                try FileManager.default.createDirectory(at: MemoryDiagnostics.directory, withIntermediateDirectories: true)
                try heartbeatEncoder.encode(heartbeat).write(to: MemoryDiagnostics.heartbeatFile, options: .atomic)
            } catch {
                MemoryDiagnostics.logger.error("write heartbeat: \(error.localizedDescription, privacy: .public)")
            }
        }

        /// phys_footprint (what jetsam compares against the limit) and the
        /// kernel's own peak since process start (ledger_phys_footprint_peak,
        /// zero when the kernel does not fill it), from TASK_VM_INFO.
        static func footprint() -> (current: UInt64, peak: UInt64) {
            var info = task_vm_info_data_t()
            let fullCount = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
            var count = mach_msg_type_number_t(fullCount)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: fullCount) { reboundPointer in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), reboundPointer, &count)
                }
            }
            guard result == KERN_SUCCESS else {
                return (0, 0)
            }
            var peak: UInt64 = 0
            if let offset = MemoryLayout<task_vm_info_data_t>.offset(of: \.ledger_phys_footprint_peak),
               Int(count) * MemoryLayout<integer_t>.size >= offset + MemoryLayout<Int64>.size
            {
                peak = UInt64(max(0, info.ledger_phys_footprint_peak))
            }
            return (info.phys_footprint, peak)
        }

        static func availableMemory() -> UInt64 {
            UInt64(os_proc_available_memory())
        }
    }
#endif
