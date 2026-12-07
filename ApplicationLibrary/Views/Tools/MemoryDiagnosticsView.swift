#if os(iOS)
    import Charts
    import Library
    import Perception
    import SwiftUI

    /// Tools > Debug > Memory Diagnostics (orchestra#22): the Network
    /// Extension's footprint over time, unclean exits, the handoff probe and
    /// the export for scripts/analyze-memory.py. See
    /// docs/design/device-test-runbook.md.
    @MainActor
    public struct MemoryDiagnosticsView: View {
        @Environment(\.scenePhase) private var scenePhase
        @State private var viewModel = MemoryDiagnosticsViewModel()
        @State private var probe = HandoffProbe()
        @State private var enabled = Variant.inDebug
        @State private var confirmClear = false

        public init() {}

        private static let gateSteady: UInt64 = 40 * 1024 * 1024
        private static let gatePeak: UInt64 = 43 * 1024 * 1024

        public var body: some View {
            WithPerceptionTracking {
                FormView {
                    Section {
                        Toggle("Record Samples", isOn: $enabled)
                            .onChangeCompat(of: enabled) { newValue in
                                Task { await viewModel.setEnabled(newValue) }
                            }
                        FormButton {
                            Task { await viewModel.sampleNow() }
                        } label: {
                            Label("Sample Now", systemImage: "gauge.with.dots.needle.33percent")
                        }
                        FormButton {
                            Task { await share() }
                        } label: {
                            Label("Share Data", systemImage: "square.and.arrow.up")
                        }
                        FormButton(role: .destructive) {
                            confirmClear = true
                        } label: {
                            Label("Clear Data", systemImage: "trash")
                        }
                    } header: {
                        Text("Recording")
                    } footer: {
                        Text("The VPN extension samples its memory every 10 seconds (every second for a minute after a network change or wake) into the App Group. Off by default in release builds. Share exports one JSONL file for scripts/analyze-memory.py.")
                    }

                    summarySection
                    chartSection
                    probeSection
                    eventsSection
                }
                .navigationTitle("Memory Diagnostics")
                .alert($viewModel.alert)
                .confirmationDialog("Delete all recorded samples, events and probe results?", isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("Clear Data", role: .destructive) {
                        Task { await viewModel.clear() }
                    }
                }
                .refreshable {
                    await viewModel.reload()
                }
                .task {
                    await viewModel.loadPreferences()
                    enabled = viewModel.enabled
                    await probe.load()
                    await viewModel.reload()
                }
                .onChangeCompat(of: scenePhase) { phase in
                    switch phase {
                    case .active:
                        probe.recordLifecycle("app_active")
                    case .background:
                        probe.recordLifecycle("app_background")
                    default:
                        break
                    }
                }
                .onDisappear {
                    probe.stop()
                }
            }
        }

        @ViewBuilder
        private var summarySection: some View {
            let summary = viewModel.summary
            Section {
                if summary.sampleCount == 0 {
                    Text(viewModel.isParsing ? "Loading..." : "No samples yet. Turn on recording and connect the VPN.")
                        .foregroundStyle(.secondary)
                } else {
                    if let latest = summary.latest {
                        FormTextItem("Footprint", Self.mebibytes(latest.footprint ?? 0))
                        FormTextItem("Available", Self.mebibytes(latest.available ?? 0))
                        if let footprint = latest.footprint, let available = latest.available, available > 0 {
                            FormTextItem("Process Limit (footprint + available)", Self.mebibytes(footprint + available))
                        }
                        FormTextItem("Go Heap In Use", Self.mebibytes(UInt64(max(0, latest.heapInUse ?? 0))))
                        FormTextItem("GOMEMLIMIT / GOGC", "\(Self.mebibytes(UInt64(max(0, latest.memoryLimit ?? 0)))) / \(latest.gcPercent ?? 0)")
                        FormTextItem("GC Cycles / Goroutines", "\(latest.gcCycles ?? 0) / \(latest.goroutines ?? 0)")
                        ForEach(latest.endpoints ?? [], id: \.self) { endpoint in
                            FormTextItem(LocalizedStringKey(endpoint.tag), "\(endpoint.state)\(endpoint.connected ? "" : " (down)")")
                        }
                        FormTextItem("Last Sample", Self.relative(latest.t))
                    }
                    FormTextItem("Peak Footprint", Self.mebibytes(summary.peakFootprint))
                        .foregroundStyle(summary.peakFootprint > Self.gatePeak ? .red : .primary)
                    FormTextItem("Steady (median, last 15 min)", Self.mebibytes(summary.steadyFootprint))
                        .foregroundStyle(summary.steadyFootprint > Self.gateSteady ? .red : .primary)
                    FormTextItem("Min Available", Self.mebibytes(summary.minAvailable))
                    FormTextItem("Unclean Exits (memory suspects)", "\(summary.uncleanExits) (\(summary.suspectedJetsams))")
                    FormTextItem("Samples", "\(summary.sampleCount) since \(Self.relative(summary.firstT))")
                }
            } header: {
                Text("Network Extension")
            } footer: {
                Text("ADR 0001 gate: steady ≤ 38–40 MiB, peak ≤ 43 MiB, no per-process-limit jetsam in 24 h. The analyzer script gives the verdict; this is a preview.")
            }
        }

        @ViewBuilder
        private var chartSection: some View {
            if #available(iOS 16.0, *), viewModel.points.count > 1 {
                Section("Footprint (last 6 h)") {
                    Chart(viewModel.points) { point in
                        LineMark(
                            x: .value("Time", point.date),
                            y: .value("MiB", Double(point.footprint) / 1_048_576)
                        )
                    }
                    .chartYAxisLabel("MiB")
                    .frame(height: 180)
                }
            }
        }

        @ViewBuilder
        private var probeSection: some View {
            Section {
                ForEach($probe.targets) { $target in
                    HStack {
                        Text(target.label)
                            .font(.body.monospaced())
                            .frame(width: 32, alignment: .leading)
                        TextField("http://peer.overlay/", text: $target.url)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(probe.isRunning)
                        if let status = probe.statuses[target.label] {
                            Image(systemName: status.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(status.ok ? .green : .red)
                        }
                    }
                }
                if probe.isRunning {
                    if let outage = probe.outageStartedAt {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            FormTextItem("Outage", String(format: "%.0f s", context.date.timeIntervalSince(outage)))
                        }
                    }
                    if let recovery = probe.lastRecovery {
                        FormTextItem("Last Recovery", String(format: "%.1f s", recovery))
                    }
                    FormButton {
                        probe.stop()
                    } label: {
                        Label("Stop Probe", systemImage: "stop.circle")
                    }
                } else {
                    FormButton {
                        probe.start()
                    } label: {
                        Label("Start Probe", systemImage: "play.circle")
                    }
                    .disabled(!probe.canStart)
                }
            } header: {
                Text("Handoff Probe")
            } footer: {
                Text("One HTTP request per second to a host on each overlay, through the tunnel. Keep this screen open while switching Wi-Fi/cellular; recovery is the time from the first failure until every target answers again. Results are part of the shared data.")
            }
        }

        @ViewBuilder
        private var eventsSection: some View {
            if !viewModel.events.isEmpty {
                Section("Events") {
                    ForEach(viewModel.events) { event in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(event.name)
                                    .font(.body.monospaced())
                                    .foregroundStyle(event.name == "unclean_exit" ? .red : .primary)
                                Spacer()
                                Text(event.date, style: .time)
                                    .foregroundStyle(.secondary)
                            }
                            if !event.detail.isEmpty {
                                Text(event.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                    }
                }
            }
        }

        private func share() async {
            do {
                let url = try await viewModel.export()
                presentShareSheet(url)
            } catch {
                viewModel.alert = AlertState(action: "export memory diagnostics", error: error)
            }
        }

        private static func mebibytes(_ bytes: UInt64) -> String {
            String(format: "%.1f MiB", Double(bytes) / 1_048_576)
        }

        private static func relative(_ milliseconds: Int64) -> String {
            let date = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
            return RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
        }
    }
#endif
