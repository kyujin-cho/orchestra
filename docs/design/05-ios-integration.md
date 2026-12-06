# 05 — iOS Integration Design

Summary: This document specifies how the `netbird` endpoint integrates into the renamed `sing-box-for-apple` app shell and its `NEPacketTunnelProvider`: `libbox` build wiring, App Group file paths (and why `StatePath` must never be set on iOS), `includeAllNetworks` guardrails, `NWPathMonitor` bridging to NetBird `netevents`, login and notification UX, the 50 MiB memory budget and measurement plan, and Wi-Fi/cellular handoff behavior.

Status: Draft (2026-12-07)

## 1. `libbox` build and Apple platform wiring

- **Build entry point**: `sing-box: cmd/internal/build_libbox/main.go` (`make lib_apple` runs `go run ./cmd/internal/build_libbox -target apple`, `research/01 §6.3`).
- **Build tags**: add `with_netbird` plus the NetBird footprint tags (`nb_omit_acme`, `nb_omit_vnc`, `nb_omit_ssh`, `nb_omit_capture`, `nb_omit_metrics`, `nb_omit_tpm`, `nb_omit_socks5`, per [ADR 0004](adr/0004-netbird-fork-strategy.md)) to `sharedTags` / `darwinTags` in `cmd/internal/build_libbox/main.go:66-69`. Keep `with_gvisor` **off** so sing-box does not link a second gVisor (`research/01 §6.2`, `research/03 §2`).
- **`with_low_memory`**: `build_libbox` already passes `-tags-not-macos=with_low_memory` (`research/01 §6.3`), so iOS/tvOS targets automatically get low-memory buffer pools.
- **Output**: `Libbox.xcframework` replaces the xcframework linked by the renamed app shell (`sing-box-for-apple` fork).
- **Platform metadata hook (for [ADR 0005](adr/0005-reported-identity.md))**: expose `OSName() string` and `OSVersion() string` on `libbox.PlatformInterface` (or pass via `SetupOptions`), implemented in Swift using `UIDevice.current.systemName` and `UIDevice.current.systemVersion`. Go reads them in `protocol/netbird` and populates `embed.Options.OSName` / `OSVersion` (Fork Patch 3).
- **Entitlements (`research/04 §6`)**:
  - A **paid Apple Developer Program account** is required; free Personal Teams cannot sign `com.apple.developer.networking.networkextension` (`packet-tunnel-provider`).
  - Required capabilities on both app and extension App IDs: `packet-tunnel-provider`, shared **App Group**, and shared **Keychain Access Group** (`keychain-access-groups`).
  - Drop SFI's `com.apple.developer.networking.multicast` entitlement (`Extension/Extension.entitlements`) unless actually required, because Apple requires a special entitlement request for multicast (`research/04 §6`).
- **Known upstream item to verify on build (`research/01` Open Q1)**: in `sing-box-for-apple`, `Library/Network/ExtensionPlatformInterface.swift:253-257` defines `usePlatformAutoDetectControl()` and `autoDetectControl(_:)`, whereas `sing-box: experimental/libbox/platform.go:7-8` declares `UsePlatformAutoDetectInterfaceControl()` and `AutoDetectInterfaceControl(int32)`. Both paths return `false` / no-op today, so NECP socket handling is unaffected, but inspect the generated `Libbox.h` on the first `gomobile bind` in Phase 3 to confirm exact Swift protocol conformance.

## 2. Storage: App Group paths, Keychain, and the `StatePath` trap

| Data | Storage location | Rules & rationale |
|---|---|---|
| NetBird config + WG private key (`config_path`) | App Group shared directory (`<AppGroup>/netbird/config.json`), resolved via `filemanager.BasePath(ctx, ...)` | Both the containing app (which can run `Login(jwt)` during SSO, `06-auth-identity-and-policy.md`) and the NE read/write this file (`research/04 §5`). Protect with mode `0600`. |
| NetBird `StatePath` | **MUST BE EMPTY (`""`) on iOS** | In `netbird: client/internal/connect.go:308-317`, passing a non-empty `StatePath` under `GOOS=ios` ignores it and uses `mobileDependency.StateFilePath`, which is empty for `embed` (`research/02 §2.4 item 6`, `research/SYNTHESIS §5`). Leaving `StatePath == ""` selects the clean `inMemoryState` branch at `connect.go:305`. |
| NetBird `syncstore` cache | Disk-backed in `os.TempDir()` / NE container temp (`netbird: client/internal/syncstore/factory_ios.go:5-9`) | Keeps raw `SyncResponse` payloads out of the 50 MiB NE RAM budget (`research/02 §3.1`, `research/04 §1`). |
| Tailscale state (`state_directory`) | App Group (`<AppGroup>/tailscale/`) | Existing sing-box convention (`research/01 §2.3`). |
| Any OIDC/auth token persisted across app <-> NE | Shared Keychain Access Group with **`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`** | Never store tokens in plain App Group files. `AfterFirstUnlock` is mandatory because iOS on-demand VPN can start the NE while the phone is locked (`WhenUnlocked` fails) (`research/04 §4, §5`). Note: NetBird's preferred SSO path (`06-auth-identity-and-policy.md`) does not persist JWTs at all; only the WG key in `config_path` is persisted. |

## 3. `includeAllNetworks` and NECP socket loop prevention

- **Keep `includeAllNetworks = false` (SFI's default, `sing-box-for-apple: Library/Database/SharedPreferences.swift:24-36`).**
- **Why**:
  - With `includeAllNetworks = false`, Apple's NECP exempts standard sockets created inside the `NEPacketTunnelProvider` process from its own tunnel routes (`research/04 §2`, `research/01 §9.2`). NetBird's raw `net.Dial` / `net.ListenUDP` sockets (management gRPC, signal, relay QUIC/WS, STUN/TURN, WireGuard/ICE) therefore exit directly over Wi-Fi/cellular without looping into sing-box's `utun`.
  - With `includeAllNetworks = true`, Apple FB16748087 breaks in-tunnel networking from the provider, cellular binding while on Wi-Fi is denied, and `sing-tun` refuses `system`/`mixed` stacks (`research/04 §2`, `sing-tun/stack.go:72-78`).
- **UI guardrail**: if a user enables `includeAllNetworks` in app preferences while a profile contains a `netbird` (or `tailscale`) endpoint, display a clear warning banner and block or confirm before starting the tunnel.
- **`enforceRoutes`**: verify on a physical device in Phase 3 whether `enforceRoutes = true` affects the NECP provider-socket exemption (`research/SYNTHESIS §6 #4`). Keep `enforceRoutes = false` (default) until verified.
- **ICE host-candidate risk (`research/SYNTHESIS §6 #3`)**: NetBird's `IFaceBlackList` (`utun`, `wg`, `ts`) is disabled on `GOOS=ios` (`netbird: client/internal/stdnet/filter.go:19`). Verify during Phase 3 ICE logs whether sing-box's `utun` IP is advertised as a host candidate; if so, enable Fork Patch 1's iOS interface-name filter for sing-box's `utun`.

## 4. Network-change bridging and Wi-Fi/cellular handoff

Inside an iOS NE, NetBird's own network monitor is a no-op (`netbird: client/internal/networkmonitor/monitor_mobile.go`, `engine.go:2519-2523`, `research/04 §3`). Without an external signal, Wi-Fi <-> cellular handoff or sleep/wake waits 10–60 s on gRPC keepalives and ICE timeouts.

Bridging design:
1. Swift's `ExtensionPlatformInterface` already runs one deduplicated `NWPathMonitor` (`sing-box-for-apple: Library/Network/ExtensionPlatformInterface.swift:309-343`) that notifies sing-box's `NetworkManager`.
2. On every interface change (and on `wake()`), `NetworkManager.ResetNetwork` invokes `InterfaceUpdated(ctx)` on every registered endpoint (`sing-box: route/network.go:501-511`, `research/01 §9.2`).
3. `protocol/netbird.Endpoint.InterfaceUpdated(ctx)` inspects whether a default interface is currently available (`networkManager.DefaultNetworkInterface() != nil`):
   - **No interface available (offline / airplane mode)**: call `client.SetNetworkAvailable(false)` (Fork Patch 4) so NetBird pauses reconnect loops instead of burning battery and memory retrying.
   - **Interface available or changed (Wi-Fi <-> cellular / wake)**: call `client.SetNetworkAvailable(true)` followed by `client.NotifyNetworkChange()` (Fork Patch 4), which marks management, signal, and relay connections stale and sweeps them immediately (`research/02 §6`, `research/04 §3`), and wakes `runLoop` if it is sleeping in startup backoff.
4. **Do not call `setTunnelNetworkSettings` on every path change** (known to disrupt active flows across all three overlays, `research/04 §3`).
5. **Fallback if `NotifyNetworkChange` fails to recover a wedged stream**: NetBird's `ConnectClient.run` resets and rebuilds the engine on permanent stream error (`research/02 §1.2`). Target recovery time across all three overlays: **<= 30 s** (`research/00 §6 Phase 3`).

## 5. Login and status UX (app <-> NE)

Mirror SFI's existing Tailscale status and reauthentication UX (`research/01 §2.7`, `research/04 §5`):
- **IPC channel**: existing `command.sock` unix domain socket in the App Group directory (`sing-box: experimental/libbox/command_server.go:146`) carrying the new `StartedService` NetBird RPCs (`02-endpoint.md §7`).
- **Status view**: add a `NetBirdEndpointView` alongside `TailscaleEndpointView` showing:
  - Connection state (`Connecting` / `Connected` / `NeedsLogin` / `Error`), local IPv4/IPv6, FQDN, peer count, session expiry countdown (`sessionExpiresAt`), and any D10 IP collision warning banner.
  - Explicit exit-node picker (off by default, **D5**) backed by `SetNetBirdExitNode`.
  - "Sign in / Reauthenticate" button shown whenever `State == "NeedsLogin"` or session expiry is imminent.
- **Background notification**: when `nb` hits `NeedsLogin` (or approaches expiry), the NE calls `platformInterface.SendNotification` with `Identifier: "netbird-authentication"` and an `OpenURL` deep link into the containing app's NetBird login flow (`sing-box-for-apple: Library/Network/ExtensionPlatformInterface.swift:594-623`, `SFI/ApplicationDelegate.swift:33,63`).
- **Interactive login execution**: runs in the **containing app** (not inside the NE) using `ASWebAuthenticationSession` (PKCE) or NetBird device code flow, then either registers directly via `Login(jwt)` writing to App Group `config_path` or hands the single-use JWT to the NE via `NetBirdSubmitJWT` (`06-auth-identity-and-policy.md`).

## 6. Memory budget plan and measurement method

### 6.1 Budget target

- **Hard OS ceiling**: **50 MiB** whole-process `phys_footprint` on iOS 16–26 (not officially documented by Apple; may be lower on older devices, `research/04 §1`).
- **libbox baseline**: `service/oomkiller` sets `DefaultAppleNetworkExtensionMemoryLimit = 50 MiB`, `debug.SetGCPercent(50)`, and `debug.SetMemoryLimit(40 MiB)` (`sing-box: experimental/libbox/setup.go:100-111`, `service/oomkiller/policy.go:14-15`, `research/04 §1`). SFI forces `oomKillerEnabled = true` on iOS (`ExtensionProvider.swift:249-256`).
- **Target headroom**: **>= 20% headroom** (<= 38–40 MiB steady state with all three overlays active and the real company netmap; see [ADR 0001](adr/0001-design1-vs-design2.md) gate).

### 6.2 Footprint controls (layered)

1. **Compile-time pruning (D4, [ADR 0004](adr/0004-netbird-fork-strategy.md))**: `nb_omit_*` build tags (AWS/route53/certmagic, VNC, SSH, capture, metrics, TPM, socks5) plus eliminating `google/gopacket/layers`'s ~7.45 MB dirty BSS.
2. **Runtime controls**:
   - `lazy_connection`: follow management (or set `true` on large company accounts) to minimize active ICE agents and goroutines (`research/05 §5`).
   - Disk-backed `syncstore` (enabled automatically under `GOOS=ios`, `research/02 §3.1`) and mobile conntrack caps (`defaults_mobile.go`, `research/02 §6`).
   - Tune `preallocated_buffers_per_pool` on `netbirdio/wireguard-go` if worst-case ~5 MB pool overhead (`1024 * 1.7 KB * 3 pools`, `research/04 §1`) is observed in heap profiles.
   - Trigger bounded `runtime.GC()` after peer-connect bursts (mirroring NetBird's iOS SDK `conn.go:908-910`) while keeping libbox's 40 MiB soft limit.
3. **Architectural escape hatch (D1)**: if steady-state `phys_footprint` still exceeds 40 MiB or jetsam kills occur, execute Design 2 ([ADR 0001](adr/0001-design1-vs-design2.md)) to drop gVisor from the NetBird data path.

### 6.3 Measurement method (`research/04 §1`)

Measure at four checkpoints: (a) baseline SFI (`ts` + `wg` only), (b) `+nb` linked but disabled, (c) `+nb` connected idle for 15 min with real company netmap, (d) active concurrent TCP/UDP traffic + netmap reload + Wi-Fi/cellular handoff:
- **On-device live**: `os_proc_available_memory()` logged at startup and every 60 s (already wired via `sing/common/memory/memory_darwin.go:13`).
- **Xcode / Instruments**: attach Xcode Memory Gauge, VM Tracker, and Allocations to the `PacketTunnel` extension process; capture a `.memgraph` and inspect dirty regions with `footprint` and `vmmap`.
- **sing-box OOM reports**: trigger and inspect `experimental/libbox/oom_report.go` (heap, allocs, goroutine pprof dumps) when approaching the 40 MiB armed threshold.
- **Jetsam verification**: check iOS Settings > Privacy > Analytics for any `JetsamEvent-*.ips` with `per-process-limit` over a 24-hour soak test.

## 7. Failure modes (iOS-specific)

| Failure mode | iOS NE behavior |
|---|---|
| **Management unreachable on boot / on-demand start** | `startTunnel` completes immediately without waiting for NetBird; `ts` and `wg` connect normally; `nb` retries on backoff and wakes when `NWPathMonitor` reports a usable path. |
| **Login expires while app is backgrounded or phone is locked** | NE posts `UNNotification` (`OPEN_URL`), sets `State="NeedsLogin"`, and fails closed for company domains/routes. User taps notification when unlocked -> containing app runs SSO -> pushes JWT / updates App Group config. |
| **Network changes / sleep-wake** | `NWPathMonitor` -> `InterfaceUpdated` -> `SetNetworkAvailable` / `NotifyNetworkChange` sweeps stale gRPC/relay sockets. On wake races (`research/04 §3`), NetBird's internal backoff retries until the interface stabilizes. |
| **Memory pressure (`DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` critical)** | sing-box `oom-killer` flushes caches, closes idle connections, notifies `tun.Go` and `ts`, and calls `debug.FreeOSMemory()` (`research/01 §9.3`). `nb` drops idle lazy peers and relies on D4/D1 budget headroom. |
| **Netmap changes mid-connection** | `syncstore` writes to disk; sing-box swaps `routeSnapshot` atomically without calling `setTunnelNetworkSettings`, so no iOS interface bounce occurs. |
| **Same IP in `ts` and `nb`** | `NetBirdEndpointView` displays `CollisionWarning`; router enforces **D10** (`nb` precedence for exact `/32` collisions). |
