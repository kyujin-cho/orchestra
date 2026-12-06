# 01 — NetBird Fork Specification

Summary: This document specifies why a NetBird fork is mandatory starting in Phase 0/1 (not deferred to Phase 5), details every patch required on top of NetBird `v0.84.1` (iOS netstack guards, proto rename, OS/version hooks, `netevents` hook, decoded netmap and status listener accessors, footprint build tags, and the optional Design 2 device seam), and defines the rebase and upstreaming policy. See [ADR 0004](adr/0004-netbird-fork-strategy.md) for decisions **D3** and **D4**, [ADR 0002](adr/0002-proto-namespace-conflict.md) for **D2**, and [ADR 0005](adr/0005-reported-identity.md) for **D7**.

Status: Draft (2026-12-07)

## 1. Why a fork is mandatory even for Design 1

On macOS (`GOOS=darwin`), `github.com/netbirdio/netbird/client/embed` runs in netstack mode unpatched, so the macOS CLI dev harness can start without the fork (`research/02 §2.4`). On iOS (`GOOS=ios`), unpatched `client/embed` fails or panics at four separate points (`research/02 §2.4`, `research/SYNTHESIS §1 #1`):

1. **`client/iface/iface_new_ios.go:12-21`**: unconditionally calls `device.NewTunDevice(..., opts.MobileArgs.TunFd)` and ignores `netstack.IsEnabled()`. Because `embed` passes `MobileDependency{}` (zero value), `TunFd == 0` and `TunDevice.Create` fails with `ErrInvalidTunnelFD` (`netbird: client/iface/device/device_ios.go:44-64`).
2. **`client/internal/engine.go:2296-2300`**: on `GOOS=ios`, `wgInterfaceCreate()` calls `e.mobileDep.NetworkChangeListener.SetInterfaceIP(...)` without checking whether `NetworkChangeListener` is nil, causing a nil-interface panic.
3. **`client/internal/engine.go:2328-2330`**: on `GOOS=ios`, `newDnsServer()` calls `dns.NewDefaultServerIos(..., e.mobileDep.DnsManager, ...)` with a nil `DnsManager`.
4. **`client/internal/dns/upstream_ios.go:73-94`**: for overlay or routed upstreams (`needsPrivate`), `GetClientPrivate` calls `getInterfaceIndex(iface.Name())` and binds via `IP_BOUND_IF`. No OS utun interface exists in netstack mode.

In addition, four non-iOS-crash gaps require fork patches for production viability:
- **Protobuf init panic** (`daemon.LogLevel` conflict with sing-box, [ADR 0002](adr/0002-proto-namespace-conflict.md)).
- **Memory footprint**: unpruned `embed` adds ~10 MB idle `phys_footprint` on darwin before any peer starts (~7.45 MB from `gopacket/layers` BSS) (`research/03 §7`, [ADR 0004](adr/0004-netbird-fork-strategy.md)).
- **Network-change bridging**: `embed` passes no `netevents.Manager` (`netMgr == nil`) and the network monitor is disabled in netstack mode (`research/02 §1.2, §7`, `research/04 §3`).
- **Identity, sync, and route control**: `embed` cannot pass iOS OS name/version context keys, expose `peer.Status` push events or decoded `NetworkMap`, control exit-node selection, or call `ExtendAuthSession` (`research/02 §1.1, §3.1–3.2, §5.3, §8`).

## 2. Base tag and repository setup

- **Base tag**: NetBird `v0.84.1` (latest stable release; verified locally in `netbird` git tags and used in the Phase 0 dependency spike, `research/03 §1`).
- **Diff against `main` (`c6e0765ad`)**: verified via `git diff v0.84.1 HEAD` on proto files. There are **zero changes** to `shared/management/proto/management.proto` or `shared/signal/proto/signalexchange.proto`. Only `client/proto/daemon.proto` (`force_relay`, `clientRoutesDisabled`, `RunningConfig`) and `shared/management/proto/proxy_service.proto` (`certificate_issued_at`) changed (`research/02` intro).
- **Module path**: keep `module github.com/netbirdio/netbird` in the fork's `go.mod` and wire it from the sing-box fork via `replace github.com/netbirdio/netbird => github.com/<owner>/netbird <fork-tag-or-pseudo>`. Keeping the module path unchanged avoids rewriting hundreds of internal import paths on every rebase.

## 3. Patch inventory

Each patch must live as a clean, self-contained commit (or small topic commit stack) on the fork branch.

### Patch 1: iOS and desktop netstack guards (Mandatory, Phase 0/1)

| File | Change | Why |
|---|---|---|
| `client/iface/iface_new_ios.go:12-21` | Check `if netstack.IsEnabled()` before constructing `NewTunDevice`; when true, construct `device.NewNetstackDevice(...)` with `tunOwnedByOS: false`, mirroring `client/iface/iface_new.go:17-18`. | Prevents `ErrInvalidTunnelFD` under `GOOS=ios` (`research/02 §2.4`). |
| `client/internal/engine.go:2296-2300` | Guard `if e.mobileDep.NetworkChangeListener != nil` around `SetInterfaceIP` and `SetInterfaceIPv6`. | Prevents nil-interface panic in `wgInterfaceCreate()` (`research/02 §2.4`). |
| `client/internal/engine.go:2328-2330` | When `netstack.IsEnabled()` (or `e.mobileDep.DnsManager == nil`), construct `dns.NewDefaultServer(...)` instead of `dns.NewDefaultServerIos(...)`. | Uses `ServiceViaMemory` with noop host manager instead of nil `DnsManager` (`research/02 §2.4, §4.1`). |
| `client/internal/dns/upstream_ios.go:76-82` | When `needsPrivate` is true and `u.wgIface.GetNet() != nil`, call `ExchangeWithNetstack(ctx, u.wgIface.GetNet(), r, upstream)` instead of `GetClientPrivate`. | Avoids `IP_BOUND_IF` on a nonexistent utun (`research/02 §2.4`). |
| `client/internal/dns/upstream_general.go:39-54` | Apply the same `needsPrivate` check (overlay network + selected routes) on non-iOS netstack builds so overlay/routed NS upstreams dial via `ExchangeWithNetstack` instead of leaking onto the host interface (`research/02 §4.1`, verified at `upstream_general.go:40-48`). | Fixes overlay/routed DNS upstreams on the macOS CLI dev harness too. |
| `client/internal/stdnet/filter.go:19` | Add an opt-in hook or allow the `IFaceBlackList` check to exclude a caller-specified interface name (sing-box's `utun`) on `GOOS=ios` if Phase 3 testing shows the sing-box `utun` is advertised as an ICE host candidate (`research/02 §6`, `research/SYNTHESIS §6 #3`). | Avoids advertising sing-box's own `utun` as an ICE host candidate. |

### Patch 2: Protobuf `daemon` package rename (Mandatory, Phase 0/1; see [ADR 0002](adr/0002-proto-namespace-conflict.md))

| File | Change | Why |
|---|---|---|
| `client/proto/daemon.proto:9` | Change `package daemon;` to `package netbird.daemon;` and regenerate `client/proto/daemon.pb.go` via `./client/proto/generate.sh`. | Eliminates the `init()` registration panic over `daemon.LogLevel` without changing sing-box's `/daemon.StartedService/*` gRPC paths (`research/03 §5`). |

### Patch 3: Honest OS identity and version hooks (Mandatory for Phase 3/4; see [ADR 0005](adr/0005-reported-identity.md))

| File | Change | Why |
|---|---|---|
| `client/embed/embed.go` | Add `OSName string` and `OSVersion string` fields to `embed.Options`. In `Start`, attach them to the engine context using `system.OsNameCtxKey` and `system.OsVersionCtxKey` when non-empty. | Replaces literal `"sysName"` / `"swVersion"` on iOS with real `UIDevice.systemName` / `systemVersion` (`research/02 §8`). |
| Build flag (no code edit) | Pass `-X github.com/netbirdio/netbird/version.version=0.84.1-<forkname>` (or leave `"development"` if IT chooses Option B of D7). | Honest version reporting that passes `NBVersionCheck` (`research/05 §6`). |

### Patch 4: Network-change (`netevents`) hook (Mandatory for Phase 3 iOS handoff)

| File | Change | Why |
|---|---|---|
| `client/embed/embed.go` | Instantiate a `*netevents.Manager` in `Client.Start`, pass `internal.WithNetEvents(netMgr)` to `internal.NewConnectClient` (mirroring `client/ios/NetBirdSDK/client.go:226-243`), and expose `SetNetworkAvailable(available bool)` and `NotifyNetworkChange()` methods on `*embed.Client`. | In netstack mode, NetBird's own network monitor is disabled (`engine.go:2519-2523`) and `monitor_mobile.go` is a stub (`research/02 §6, §7`). Bridging sing-box's `NWPathMonitor`-backed `InterfaceUpdated` avoids 10–60 s stale-stream recovery stalls on Wi-Fi/cellular handoff (`research/04 §3`). |
| `client/internal/network_change.go:440-446` | Ensure `NetEventsFor` returns the injected `netevents.Manager` even when `netstack.IsEnabled()` is true (currently returns nil in netstack mode, `research/02 §7`). | Lets management, signal, and relay clients actually receive the sweep/pause events. |

### Patch 5: Decoded netmap, status listener, route control, and session extension accessors (Phase 1–4)

| Surface on `*embed.Client` | Underlying NetBird mechanism | Why |
|---|---|---|
| `SubscribeStatus() (id string, ch <-chan struct{}, unsubscribe func())` (or `SetConnectionListener`) | Wraps unexported `c.recorder` (`client/internal/peer/status.go:1316, 1475-1500`) | Replaces polling `Status()` (which triggers 5 s management/STUN/TURN probes, `research/02 §1.2`) and surfaces `StatusNeedsLogin` immediately (`research/02 §3.2`). |
| `LatestNetworkMap() (*mgmProto.NetworkMap, uint64, error)` | Exposes the engine's already-decoded `*mgmProto.NetworkMap` and serial (or adds a netmap-update callback) | Avoids re-decoding `NetworkMapEnvelope` in sing-box on every sync poll (`research/SYNTHESIS §3`, `research/02 §3.1`). |
| `SelectedRoutes() map[route.HAUniqueID]struct{}` + `SelectExitNode(netID string)` / `DeselectAllExitNodes()` | Mirrors `client/ios/NetBirdSDK/client.go:595-810` (`SelectRoute`/`DeselectRoute`) | Prevents `embed` from implicitly auto-selecting an exit node (Decision D5, `research/02 §3.4`, `research/05 §2.5`). |
| `ExtendAuthSession(ctx context.Context, jwt string) error` | Wraps `engine.ExtendAuthSession(ctx, jwt)` (`client/internal/engine_authsession.go:83-97`) | Enables session refresh before expiry without tearing down the engine (`research/02 §5.3`, `research/05 §6`). |
| `DNSAddress() (netip.AddrPort, bool)` | Exposes `engine.dnsServer.DnsIP()` / port (default `<lastIP>:53`) | Single source of truth for the `netbird` DNS transport target (`research/02 §4.1`). |
| `AuthState() (needsLogin bool, sessionExpiresAt *time.Time)` | Reads recorder state and `SyncResponse.sessionExpiresAt` without running network probes | Drives the iOS re-login notification and countdown UI (`research/02 §1.2, §5.3`). |

### Patch 6: Footprint build tags and `gopacket/layers` elimination (Phase 1–3; see [ADR 0004](adr/0004-netbird-fork-strategy.md))

Follow Tailscale's `ts_omit_*` pattern (`sing-box: cmd/internal/build_libbox/main.go:66`):

| Build tag | Targets gated / stubbed | Expected impact |
|---|---|---|
| `nb_omit_acme` | `encryption/route53.go`, `encryption/letsencrypt.go` (server-side ACME/Route53 helpers sharing the `encryption` package) | Drops `libdns/route53`, 52 `aws-sdk-go-v2` pkgs, 23 `smithy-go` pkgs, `certmagic`, `acmez`, `zerossl`; **eliminates `libdns/route53` version conflict** (`research/03 §5, §7`; verified via `ls encryption/`). |
| `nb_omit_vnc` | `client/internal/engine_vnc*.go` | Drops `client/vnc/server` (~158 KB) and `ebitengine/purego` VNC bindings (`research/03 §7`). |
| `nb_omit_ssh` | `client/internal/engine_ssh.go` | Drops `client/ssh/server` (~91 KB), `gliderlabs/ssh`, `pkg/sftp`, `creack/pty` (`research/02 §9`, `research/03 §7`). |
| `nb_omit_capture` | `client/embed/capture.go`, `util/capture` hook | Drops packet capture helpers and one `gopacket/layers` importer (`research/03 §7`). |
| `nb_omit_metrics` | `client/internal/metrics` | Drops `prometheus/client_golang` (~57 KB) (`research/02 §9`, `research/03 §7`). |
| `nb_omit_tpm` | `client/internal/tpm` | Drops `google/go-tpm` (unused on iOS) (`research/02 §9`). |
| `nb_omit_socks5` | `client/iface/netstack` SOCKS5 branch (`NB_NETSTACK_SKIP_PROXY` is always true for embed) | Drops `things-go/go-socks5` (`research/02 §9`). |
| **`gopacket/layers` removal** | 10 non-test files import `github.com/google/gopacket/layers` (`uspfilter/{filter,nat,peer_index,tracer}.go`, `conntrack/icmp.go`, `wgproxy/{loopback/wrapper,udp/rawsocket}.go`, `dns/{response_writer,service_memory}.go`, `util/capture/text.go`; verified via `git grep`) | **Largest memory win: ~7.45 MB dirty BSS + 466 KB init heap** (`research/03 §7`). First verify whether `github.com/gopacket/gopacket` avoids the 65,536-entry init table; if not, replace those 9 remaining callers (after `nb_omit_capture`) with minimal hand-rolled IP/UDP/TCP/ICMP parsing (or `gvisor.dev/gvisor/pkg/tcpip/header` while Design 1 links gVisor). |
| `nb_omit_rosenpass` (Tier 2, optional) | `client/internal/rosenpass` | Drops `cunicu.li/go-rosenpass` and 13 `circl` packages; **eliminates the global `cloudflare/circl` replace** if company NetBird does not use Rosenpass (`research/03 §4.3`). |
| `nb_omit_relay_quic` (Tier 2, optional) | `shared/relay/client/dialer/quic` | Drops the duplicate upstream `quic-go` stack (16 pkgs, ~242 KB), forcing WebSocket relay only (`research/03 §4.2, §7`). Only enable if Phase 3 memory requires it. |

### Patch 7: Design 2 injected `tun.Device` seam (Deferred; triggered only by [ADR 0001](adr/0001-design1-vs-design2.md) gate)

Only implemented if Phase 3 measurements fail the Design 1 gate:
- Add `client/iface/device/device_injected.go` implementing `iface.WGTunDevice` around a caller-provided `wgbackend.TUN` (`wireguard-go`'s batch `Read(bufs, sizes, offset)` / `Write(bufs, offset)` interface) wrapped in `FilteredDevice` (`research/02 §2.5`).
- Branch on the injected device inside `client/iface/iface_new*.go` (including `iface_new_ios.go`) when `embed.Options.InjectedTUN != nil`.
- Expose an in-process DNS exchange hook (`ExchangeDNS(ctx, *dns.Msg) (*dns.Msg, error)`) invoking `HandlerChain.ServeDNS` (or route `<lastIP>:53` packets through the injected `tun.Device`), because `wgIface.GetNet()` is nil without gVisor netstack (`research/02 §2.5`, `03-dns.md`).
- Gate `client/internal/dns/tcpstack.go` and `client/firewall/uspfilter/forwarder` so `gvisor.dev/gvisor` drops completely out of the iOS binary.

## 4. Fork maintenance and rebase policy

- **Branch structure**: single topic branch `sb-ios-embed` based on NetBird release tags (starting at `v0.84.1`). Never merge `main` commits piecemeal into the fork; rebase cleanly onto the next NetBird stable tag (`v0.85.x`, etc.).
- **Patch discipline**:
  - Keep every patch in Section 3 as one atomic commit with a clear prefix (`ios-netstack:`, `proto:`, `embed:`, `omit-tags:`).
  - Keep `client/proto/daemon.pb.go` regeneration in its own commit (or rerun `./client/proto/generate.sh` right after rebasing `client/proto/daemon.proto`). Never hand-edit `.pb.go`.
  - Never modify `shared/management/proto/management.proto` or `shared/signal/proto/signalexchange.proto` so wire compatibility with NetBird Cloud and self-hosted servers is guaranteed.
- **Rebase verification checklist**:
  1. `go test ./client/embed/... ./client/internal/dns/...` passes on darwin.
  2. `GOOS=ios GOARCH=arm64 CGO_ENABLED=1 go build -tags "..." ./client/embed` passes.
  3. `go list -deps ./client/embed` confirms zero AGPL directories (`management/`, `signal/`, `relay/`, `combined/`) entered the graph (`research/05 §8`).
  4. `go tool nm` / `phys_footprint` regression check confirms `nb_omit_*` tags still exclude AWS, VNC, SSH, and `gopacket/layers`.

## 5. Upstreaming candidates

| Patch | Upstreamability to `netbirdio/netbird` | Notes |
|---|---|---|
| Patch 1 (`iface_new_ios.go` netstack guard, `engine.go` nil guards, `upstream_ios.go` / `upstream_general.go` netstack path) | **High** | Fixes a real bug (`upstream_general.go:40` already has a `TODO` for this) and makes `client/embed` functional on `GOOS=ios`. |
| Patch 3 (`OSName` / `OSVersion` on `embed.Options`) | **High** | Small, clean addition useful to any mobile embedder. |
| Patch 4 (`WithNetEvents` / `NotifyNetworkChange` on `embed.Client`) | **High** | Mirrors NetBird's own iOS SDK and benefits any mobile `client/embed` user. |
| Patch 6 (`nb_omit_*` build tags, `encryption/route53.go` separation) | **Medium–High** | Separating server-only ACME/Route53 out of `encryption` benefits NetBird's own mobile SDK binary size too. |
| Patch 5 (status listener / decoded netmap / exit-node controls on `embed`) | **Medium** | Useful to embed users, though upstream may prefer narrower public interfaces. |
| Patch 2 (`client/proto` rename to `netbird.daemon`) | **Low (keep fork-local)** | Breaks upstream NetBird CLI-to-daemon gRPC compatibility; strictly specific to coexisting with sing-box's `package daemon;`. |
| Patch 7 (Design 2 `InjectedTUN`) | **Low–Medium** | Specialized for multi-tunnel VPN embedders; keep fork-local unless upstream wants a `tun.Device` seam. |
