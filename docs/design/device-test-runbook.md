# Device test runbook: memory, handoff, ICE and the D1 gate

Summary: the step-by-step procedure for [orchestra#22](https://github.com/kyujin-cho/orchestra/issues/22) on a physical iPhone: memory checkpoints M2–M4, Wi-Fi ↔ cellular handoff and sleep/wake recovery, the ICE host-candidate audit, the `enforceRoutes` check and the posture-check confirmation (#8). It ends with evaluating the [ADR 0001](adr/0001-design1-vs-design2.md) gate from the exported data with `scripts/analyze-memory.py`.

Status: Ready to run (2026-12-07). Background: [05-ios-integration.md §6](05-ios-integration.md), [08-test-plan.md §4](08-test-plan.md), [research/04 §1–§3](research/04-ios-ne-constraints.md).

## 0. What the build records

The app ships the instrumentation this runbook relies on (orchestra#22).

| Piece | Where | What |
|---|---|---|
| Sampler | Network Extension (`Library/Network/MemoryDiagnosticsRecorder.swift`) | Every 10 s: `phys_footprint` and the kernel's peak footprint (`task_info(TASK_VM_INFO)`), `os_proc_available_memory()`, Go heap in use / live / goal, Go total, stacks, GC cycles, the GOMEMLIMIT and GOGC in effect, goroutines, and each endpoint's state (`nb`: state + management/signal up + peers; `ts`: IPN backend state; `wg`: last handshake age). Every 1 s for 60 s after a network path change or a wake. |
| Events | same file | `start`, `stop`, `sleep`, `wake`, `path` (the new path description), `recording`, `unclean_exit` (see below). |
| Unclean-exit detection | heartbeat file | The extension rewrites `heartbeat.json` on every tick and marks it clean in `stopTunnel`. At the next start an unclean heartbeat becomes an `unclean_exit` event with the last footprint, peak and available memory, classified as `jetsam_memory` (less than 6 MiB was available), `go_crash` (the Go crash log was written after the last heartbeat), `upgrade` (a different app build was running: installing a build kills the extension) or `unknown`. |
| Files | App Group `Diagnostics/` | `memory.jsonl` (+ `memory.1…4.jsonl`, 2 MiB each, about 3 days at 10 s), `probe.jsonl` (+2), `heartbeat.json`. |
| os_log | subsystem `dev.bluehouse.orchestra.diagnostics`, category `memory` | One `notice` line per sample and per event, so a sysdiagnose or `log collect` has the same numbers. |
| UI | Tools → Debug → **Memory Diagnostics** (iOS) | Recording toggle, Sample Now, Share Data, Clear Data, current/peak/steady footprint, available memory, the inferred process limit, a 6 h chart, events, and the **Handoff Probe**. |
| Handoff probe | same screen (`HandoffProbe.swift`) | One HTTP GET per second (fresh connection, 2 s timeout) to one URL per overlay, through the tunnel; every result goes to `probe.jsonl`. A TCP connect alone would prove nothing: the tunnel's stack completes the handshake locally before the overlay dials. |
| Go side | orchestra-core | `LibboxReadRuntimeMemoryStats()`, `CommandServer.EndpointDiagnostics()`, and a debug log line from the `nb` endpoint listing every up interface with its addresses (for the ICE audit, §8). |

Recording is **on by default in Debug builds and off in Release builds**; the toggle on the Memory Diagnostics screen turns it on (it takes effect at once, no reconnect). With recording off the extension still rewrites the heartbeat every 60 s, so unclean exits are always detected. The cost while on is one `task_info`, one `runtime/metrics` read, one endpoint-state read from cached status and one ~400-byte file append every 10 s.

Export: **Share Data** writes one JSONL file (a `meta` line with the device model, iOS version and app version, then every record in time order) and opens the share sheet. AirDrop it to the Mac.

## 1. Prerequisites

- **Device**: the oldest or tightest-RAM iPhone available (08 §4.1). Note its model identifier (the export's `meta.device`, e.g. `iPhone14,5`) and iOS version. Settings → Privacy & Security → Analytics & Improvements → **Share iPhone Analytics on** (needed for `JetsamEvent-*.ips`).
- **Mac**: Xcode, the orchestra-core checkout at `../orchestra-core` with the orchestra#22 Go change merged, Go per `go.mod`, Python 3.9+.
- **Apple team**: a paid Developer Program team (the Network Extension entitlement). App IDs `dev.bluehouse.orchestra` and `.extension` (plus the other embedded extensions) and the App Group `group.dev.bluehouse.orchestra` registered, or let Xcode's automatic signing create them.
- **Lab** (08 §3): self-hosted NetBird with a reusable setup key and Peer B serving HTTP on its overlay IP; Headscale with one node serving HTTP; the WireGuard server with an HTTP service on `10.10.0.0/24`. These three HTTP URLs are the handoff probe targets.
- **Company network (M3 only)**: IT sign-off from #8 and the posture policy that applies to this device.

## 2. Build and install

1. Rebuild `Libbox.xcframework` from orchestra-core (it is gitignored at the app root and must match the Swift code: the app calls `LibboxReadRuntimeMemoryStats` and `endpointDiagnostics`):
   ```sh
   cd ../orchestra-core
   git checkout orchestra && git pull
   make lib_install          # SagerNet gomobile v0.1.13 into $(go env GOPATH)/bin, once
   go run ./cmd/internal/build_libbox -target apple -platform ios,iossimulator
   ```
   `build_libbox` replaces `../sing-box-for-apple/Libbox.xcframework`. Add `,macos` to `-platform` if you also build SFM. If you keep gomobile elsewhere, point `GOPATH` at a directory whose `bin` holds `gomobile` and `gobind` and keep `GOMODCACHE=$(go env GOMODCACHE)` so the module cache doesn't move.
2. Signing: create `Local.xcconfig` next to `Orchestra.xcconfig` (gitignored):
   ```
   ORCHESTRA_DEVELOPMENT_TEAM = ABCDE12345
   ```
3. Build configuration: **measure with Release.** Debug builds run unoptimized Swift in the extension and mirror every log line to the unified log (libbox's debug flag), which skews the footprint. Use Debug only for the functional checks if convenient. In Xcode: Product → Scheme → Edit Scheme… → Run → Build Configuration → Release, select the iPhone, Run. From the command line:
   ```sh
   xcodebuild build -scheme SFI -configuration Release -destination 'generic/platform=iOS' \
     -allowProvisioningUpdates -skipMacroValidation -skipPackagePluginValidation -derivedDataPath /tmp/orchestra-dd
   xcrun devicectl list devices
   xcrun devicectl device install app --device <device-id> /tmp/orchestra-dd/Build/Products/Release-iphoneos/sing-box.app
   ```
4. On the phone: open orchestra, import the test profile (§3), Tools → Debug → Memory Diagnostics → turn **Record Samples** on (Release), connect the VPN, and check that Sample Now produces a sample with three endpoints.
5. Installing a new build kills the running extension; the next start records an `unclean_exit` with `suspect=upgrade`. That is expected and the analyzer ignores it. Clear Data after installing the build you are going to measure, so each checkpoint starts clean.

## 3. Test profile

Start from orchestra-core's `docs/orchestra/isolation-template.json` (the isolation rules must stay at index 0) and fill in the lab values. For the measurement runs:

- `log.level`: `info` (debug or trace logging costs memory; never measure with it).
- `nb`: lab `management_url`, `setup_key`, `config_path: "netbird/config.json"`, leave `lazy_connection` unset (follow management) for the baseline.
- `wg`: add `"persistent_keepalive_interval": 25` to the peer, so the WireGuard handshake stays fresh and its "connected" state means something.
- includeAllNetworks off (Settings → Packet Tunnel). The `nb` endpoint refuses to start with it on.

## 4. Data handling (all checkpoints)

1. Before a checkpoint: Memory Diagnostics → Clear Data, then note the wall-clock start time.
2. After it: note the end time, Share Data → AirDrop to the Mac. Keep the files: the export is the record attached to #22.
3. Analyze a time window:
   ```sh
   scripts/analyze-memory.py export.jsonl --since 2026-12-08T10:00 --until 2026-12-08T10:20 --min-hours 0
   scripts/analyze-memory.py export.jsonl --json m2.json --csv m2.csv     # whole file, 24 h jetsam check
   ```
   `--since/--until` take local ISO times (or Unix seconds). `--min-hours 0` turns off the 24 h requirement of the jetsam criterion for short checkpoints. `--warmup` (default 5 min) is excluded from the steady state after every extension start. Exit status: 0 pass, 1 fail, 2 incomplete, 3 bad input.
4. Jetsam reports: Settings → Privacy & Security → Analytics & Improvements → Analytics Data → `JetsamEvent-<date>-*.ips`. Open each one from the test period and search for the extension process (`Extension`); a kill shows `"reason" : "per-process-limit"` on its entry. Also: Xcode → Window → Devices and Simulators → Open Recent Logs. Record any hit as a gate failure even if the analyzer missed it.
5. Unified log (optional cross-check, or when the app's files are lost):
   ```sh
   sudo log collect --device-name "<iPhone name>" --last 26h --output orchestra.logarchive
   log show orchestra.logarchive --predicate 'subsystem == "dev.bluehouse.orchestra.diagnostics"' --style compact
   ```
   Console.app → the iPhone → filter `subsystem:dev.bluehouse.orchestra.diagnostics` shows the same lines live.
6. Xcode gauge (cross-check once per checkpoint): Debug → Attach to Process → `Extension` while the VPN is connected; the Memory gauge should agree with the sampled footprint within about 1 MiB. Attaching a debugger changes timing; detach before the measured window.

## 5. Memory checkpoints

Keep the phone on one network (Wi-Fi) for M1–M3 unless a step says otherwise.

### M1 (reference): `ts` + `wg` only

Optional but cheap: the same profile without the `nb` endpoint, connected and idle for 15 min. Gives the baseline the NetBird cost is measured against (05 §6.3 a).

### M2: lab netmap, three overlays

1. Profile with `nb` (lab), `ts`, `wg`. Clear Data, connect, wait until Memory Diagnostics shows all three endpoints connected (`nb` Connected with mgmt and signal up, `ts` Running, `wg` handshake under 180 s). Start the clock.
2. Idle 15 min with the screen locked (sleep/wake events are fine; the steady state ignores the 1 s samples after them).
3. Then 5 min active: Safari to the three probe URLs and a few large downloads over `nb` and `ts` at once (for example `curl`-sized files from Peer B and the Headscale node), plus a netmap change on the lab management (add and remove a peer, or toggle a route).
4. Export, then:
   ```sh
   scripts/analyze-memory.py m2.jsonl --since <start> --until <end> --min-hours 0
   ```
   M2 passes with steady ≤ 38 MiB (08 §4.2). Record steady, peak, minimum available, inferred limit, GOMEMLIMIT/GOGC and the non-Go footprint.

### M3: company netmap (only after the IT sign-off, #8)

1. Replace the lab `nb` with the company management URL and the credential IT approved. Confirm Tools → NetBird shows Connected and the expected peer count.
2. Same timeline as M2, with real work for the active part: company web apps, DNS lookups of company names (peer zone, custom zones, match domains), a large transfer over `nb` while one runs over `ts`. A netmap update happens on its own on a large account; note the time if you see the peer count change.
3. Analyze the window. The ADR rows checked here: steady ≤ 38–40 MiB and peak ≤ 43 MiB during the netmap update with concurrent transfers. Also note data-plane quality by hand (stalls, slow pages, failed large transfers): the gate's "acceptable TCP/UDP behaviour" row has no automatic measure.

### M4: 24 h soak

1. Company (or lab, if M3 isn't signed off yet; say which) profile, recording on, Clear Data at the start.
2. Use the phone normally for at least 24 h: at least 10 Wi-Fi ↔ cellular transitions, several sleep/wake cycles (overnight counts), normal browsing. Leave the VPN connected the whole time. Don't install builds during the soak (an install restarts the extension).
3. Export once at the end (the files hold about 3 days). Analyze the whole file without `--min-hours 0`:
   ```sh
   scripts/analyze-memory.py m4.jsonl --json m4.json
   ```
   The jetsam criterion needs ≥ 24 h of data and no `jetsam_memory` exit; an `unknown` exit makes it INCOMPLETE until the `JetsamEvent` reports (§4.4) show it was not `per-process-limit`. Check the largest sample gaps the analyzer prints: long gaps outside the night mean the extension was suspended or not running.

## 6. Wi-Fi ↔ cellular handoff and sleep/wake (≤ 30 s, all three overlays)

1. Memory Diagnostics → Handoff Probe: enter the three lab URLs (`nb` Peer B, `ts` Headscale node, `wg` server HTTP), Start Probe. All three turn green. Keep this screen open (the probe runs only while it is visible and the app is in the foreground).
2. Handoff: Control Center → Wi-Fi off. The extension records a `path` event and samples every second; the probe shows the outage counter and then **Last Recovery** once all three answer again. Wait 60 s, Wi-Fi on, wait 60 s. Repeat for at least 5 round trips (10 transitions). Also try walking out of Wi-Fi range once (a real loss rather than a toggle).
3. Sleep/wake: lock the phone for 5–10 min, unlock, return to the screen. The extension records `sleep`/`wake`; the probe records `app_background`/`app_active` and the outage after unlock.
4. Stop Probe, Share Data, then:
   ```sh
   scripts/analyze-memory.py handoff.jsonl --min-hours 0
   ```
   The handoff section lists, for every `path`/`wake` event, the seconds until each endpoint reported connected again (from the 1 s samples; endpoints not connected before the event are skipped), and every probe outage with its duration and the event that preceded it. Pass: every outage and every endpoint recovery ≤ 30 s. The endpoint-state times show which overlay is slow; the probe times are the user-visible recovery.
5. Fallback without the probe: load each probe URL in Safari right after the transition and time it with a stopwatch; record the worst of three tries per overlay.

## 7. `enforceRoutes` check

1. Settings → Packet Tunnel → **Enforce Routes** on (includeAllNetworks stays off), reconnect.
2. Repeat the M2 connect step and one handoff from §6. Pass: all three endpoints reach connected (management, signal and relay connections are provider sockets; if `enforceRoutes` removed their NECP exemption, `nb` would stay at `mgmt=down` or loop), the probe recovers within 30 s, and the extension log shows no repeated management reconnects.
3. Record the result on #22 and set Enforce Routes back to its default (off).

## 8. ICE host-candidate audit

Question (SYNTHESIS §6 #3): does NetBird advertise the sing-box utun address as an ICE host candidate? NetBird's interface blacklist (`utun`, `wt`, `wg`, `ts`, …) is not applied on iOS (`client/internal/stdnet/filter.go`), so it may.

1. A separate run (not a memory measurement): set `log.level` to `trace` and add `"log_level": "debug"` to the `nb` endpoint. NetBird's debug lines are forwarded at sing-box trace level. Optionally set `log.output` to `box.log`; the file lands in the App Group working directory, which the Files app shows under orchestra.
2. Connect, then make `nb` set up a peer connection: open Peer B's URL (with lazy connections the ICE agent starts on first traffic).
3. Collect the log (Logs tab → Share, or `box.log` from the Files app) and look for:
   - `ice audit: local interfaces (connected): en0=[…] pdp_ip0=[…] utun4=[172.19.0.1/30 fdfe:dcba:9876::1/126](blacklisted) …`: written by the `nb` endpoint when it connects and when the default interface changes. Names marked `(blacklisted)` would be excluded on every other OS.
   - `discovered local candidate candidate:… <address> <port> typ host …`: NetBird's own gathered host candidates.
4. Verdict: if any `typ host` candidate carries an address of a `utun` interface (in particular the TUN inbound's `172.19.0.1` / `fdfe:dcba:9876::1`, or any other VPN utun), the utun is advertised: open the follow-up in the NetBird fork to add an iOS interface-name exclusion hook (08 §4.3) and re-run this audit with it. If only Wi-Fi/cellular addresses (`en0`, `pdp_ip*`) appear, record "not advertised" on #22.
5. Do it once on Wi-Fi and once on cellular.

## 9. Posture check confirmation (#8)

Lab management, `nb` registered with the lab setup key. The posture policy is enforced (IT answer on #8). First delete the lab account's default allow-all policy, or gating proves nothing.

1. Create a policy that gives this device's group access to Peer B with two posture checks: NetBird version minimum ≤ 0.84.1 (the build reports `0.84.1-orchestra`, compared as `0.84.1`) and an OS-version check **with an iOS entry** (minimum ≤ the phone's iOS version). Reconnect: Peer B's URL loads. The dashboard shows the device's real iOS name and version and NetBird version `0.84.1-orchestra`.
2. Edit the OS-version check to have **no iOS entry**: within a netmap update the device loses access to Peer B (URL times out, peer count drops). Expected failure.
3. Do not attach a process check to policies covering this device: management fails it for every OS other than linux, darwin and windows, so iOS can never pass.
4. Restore the passing policy. Record both outcomes on #8 and #22.

## 10. If the gate fails or is marginal

Tuning before triggering Design 2 (the issue's tuning item), one change at a time, each followed by M2 again:

- `lazy_connection: true` on `nb` for large accounts (fewer live ICE agents and goroutines).
- The Go runtime settings are visible in the data (GOMEMLIMIT 40 MiB, GOGC 50 by default under the iOS oom-killer). NetBird's own iOS SDK uses `SetGCPercent(5)` and forces a GC after each peer connects; trying a lower GOGC is a libbox change, not a profile option.
- NetBird `Performance` buffer settings and wireguard-go pool sizes (05 §6.2).

If steady > 40 MiB or peak > 43 MiB or a `per-process-limit` kill remains after tuning, the D1 gate fails and the conditional Design 2 item (#25) starts.

## 11. Gate evaluation and what to post on #22

ADR 0001 (Design 1 passes if all hold), from the analyzer and §4.4:

| Criterion | Source | Pass |
|---|---|---|
| Steady-state `phys_footprint` | M3 window (M2 if M3 isn't possible yet; say so) | ≤ 38 MiB; 38–40 MiB is a marginal pass |
| Peak `phys_footprint` | M3 active part and M4 | ≤ 43 MiB |
| `per-process-limit` jetsam | M4 (≥ 24 h) and the JetsamEvent reports | zero |
| TCP/UDP behaviour | M3 notes | acceptable for daily work, no stalls |
| Handoff and sleep/wake | §6 | all three overlays ≤ 30 s |

Post one comment with: device model and iOS version, app build and orchestra-core commit, the analyzer output for M2, M3 and M4 (attach the `--json` reports and the exports), the handoff summary, the ICE verdict (Wi-Fi and cellular), the `enforceRoutes` result, the posture results, any JetsamEvent findings, and the decision line: "D1 decided: stay on Design 1" or "D1 decided: Design 2 triggered (#25)".

## 12. Caveats

- An `unclean_exit` with `suspect=unknown` can be a crash outside Go, a watchdog kill or a jetsam for a reason other than memory; the JetsamEvent report decides.
- While the phone sleeps the extension can be suspended: samples stop and resume on wake. That is not data loss.
- The steady state is the highest 15-minute rolling median of the 10 s samples after the warm-up. A very short window (under 15 min) falls back to its overall median.
- The analyzer's "inferred limit" is footprint + available. If it is not about 50 MiB on the test device, the ADR thresholds (derived from 50 MiB) need a second look before deciding.
- The handoff probe measures reachability from the app through the tunnel, which is what the user sees. It does not run while the app is in the background.
