# 02 — sing-box `netbird` Endpoint Design

Summary: This document specifies the `netbird` endpoint in the sing-box fork: its configuration schema (`option/netbird.go`), stage-by-stage lifecycle, asynchronous start and retry state machine, L4 data path (`DialContext` / `ListenPacket`), `PreferredAddress` / `PreferredDomain` computation, sync polling and `NetworkMapEnvelope` decoding, daemon RPC surface for iOS UI/login, single-instance guard, and failure-mode handling.

Status: Draft (2026-12-07)

## 1. File layout and registration

Mirror the `tailscale` / `openconnect` endpoint pattern (`research/01 §1.3, §2.1, §6.1`):

```text
constant/proxy.go                  # TypeNetBird = "netbird", ProxyDisplayName case
constant/dns.go                    # DNSTypeNetBird = "netbird"
option/netbird.go                  # NetBirdEndpointOptions, NetBirdDNSServerOptions
adapter/netbird.go                 # NetBirdEndpoint interface + status/auth DTOs (mirror adapter/tailscale.go)
protocol/netbird/
  endpoint.go                      # //go:build with_netbird — struct, lifecycle, Dial/Listen, Preferred*, InterfaceUpdated
  sync.go                          # //go:build with_netbird — netmap decode, PreferredAddress/Domain builder, collision check
  dns_transport.go                 # //go:build with_netbird — netbird DNS server type (see 03-dns.md)
  status.go                        # //go:build with_netbird — SubscribeNetBirdStatus, auth/reauth helpers
  port.go                          # (Deferred to Phase 5 / Design 2 only: tun.Port + FlowOutbound)
include/netbird.go                 # //go:build with_netbird — registerNetBirdEndpoint, registerNetBirdTransport
include/netbird_stub.go            # //go:build !with_netbird — option-only registration returning build-tag error
include/registry.go                # Wire into EndpointRegistry() and DNSTransportRegistry()
daemon/started_service.proto       # NetBird status/reauth/exit-node RPCs (package daemon stays unchanged)
daemon/started_service_netbird.go  # Daemon gRPC handlers for Type() == C.TypeNetBird
experimental/libbox/command_*.go   # Swift-callable libbox wrappers for NetBird status/reauth
```

Because `include/netbird_stub.go` registers the option types when `!with_netbird`, configs containing `"type": "netbird"` still parse cleanly on non-NetBird builds and fail with a clear `"NetBird is not included in this build, rebuild with -tags with_netbird"` message (`research/01 §6.1`).

## 2. Configuration options (`option/netbird.go`)

`NetBirdEndpointOptions` embeds `option.DialerOptions` (matching `option/tailscale.go:15-38`, `research/01 §8.1`) so JSON schema conventions stay uniform, **but unsupported dialer fields are rejected at construction** (Section 2.2).

### 2.1 Field mapping to `embed.Options`

| JSON field (`option/netbird.go`) | Go type | Default | Maps to `embed.Options` / behavior |
|---|---|---|---|
| `management_url` | `string` | `"https://api.netbird.io:443"` | `ManagementURL` (`netbird: client/internal/profilemanager/config.go:40`) |
| `config_path` | `string` | `"netbird/config.json"` (resolved via `filemanager.BasePath(ctx, ...)`) | `ConfigPath` (persists WG private key and peer config; in App Group on iOS, `05-ios-integration.md`) |
| `state_path` | `string` | `""` (empty) | `StatePath`. **Forced empty on `GOOS=ios`** with a startup warning if configured, because non-empty `StatePath` on iOS redirects to empty `mobileDependency.StateFilePath` (`research/02 §2.4 item 6`). |
| `device_name` | `string` | `platformInterface` device name or `os.Hostname()` + `"-<forkname>"` | `DeviceName` (`research/02 §1.1, §8`). Must never default to NetBird's iOS fallback `"hostname"`. |
| `setup_key` | `string` | `""` | `SetupKey` (mutually exclusive with `jwt_token` and `private_key` except when persisted `config_path` already holds a key, `research/02 §1.1`). |
| `jwt_token` | `string` | `""` | `JWTToken` (single-use registration/re-auth token; typically injected dynamically via in-app SSO rather than static config, `06-auth-identity-and-policy.md`). |
| `private_key` | `string` | `""` | `PrivateKey` (optional explicit override; normally persisted inside `config_path`). |
| `pre_shared_key` | `string` | `""` | `PreSharedKey` (WireGuard PSK). |
| `block_inbound` | `*bool` | **`true`** | `BlockInbound` (defaults to `true` for isolation; forces `DisableServerRoutes=true`, `research/05 §5`). |
| `block_lan_access` | `bool` | `true` | `BlockLANAccess` (no-op while `block_inbound=true`; reported in `Flags`, `research/05 §5`). |
| `disable_client_routes` | `bool` | `false` | `DisableClientRoutes` (if `true`, only overlay prefix enters `PreferredAddress`, `research/02 §3.4`). |
| `disable_ipv6` | `bool` | `false` | `DisableIPv6` (`research/02 §1.1`). |
| `accept_exit_node` | `bool` | **`false`** | Explicit toggle per **D5** (`04-routing-and-isolation.md`). When `false`, fork deselects all exit nodes and excludes `0.0.0.0/0` and `::/0` from `PreferredAddress`. |
| `exit_node` | `string` | `""` | Optional NetID of a specific exit node when `accept_exit_node=true` (**D5**). |
| `lazy_connection` | `*bool` | `nil` (follow management) | `LazyConnectionEnabled` (`research/02 §1.1`, `research/05 §5`). |
| `wireguard_port` | `*uint16` | `nil` (NetBird default 51820, fallback random) | `WireguardPort` (`research/02 §1.1`). |
| `mtu` | `uint16` | `0` (follow management, else 1280) | `MTU` (validated 576..8192 when non-zero, `research/02 §1.1`). |
| `dns_labels` | `badoption.Listable[string]` | `nil` | `DNSLabels` (`research/02 §1.1`). |
| `enable_rosenpass` | `bool` | `false` | `EnableRosenpass` (requires non-`nb_omit_rosenpass` build). |
| `rosenpass_permissive` | `bool` | `false` | `RosenpassPermissive`. |
| `preallocated_buffers_per_pool` | `int` | `0` (NetBird mobile default) | `Performance.PreallocatedBuffersPerPool` (process-global wireguard-go tuning, `research/02 §1.1`). |
| `max_batch_size` | `int` | `0` (NetBird default) | `Performance.MaxBatchSize`. |
| `log_level` | `string` | derived from sing-box log level | `LogLevel` (routed into sing-box `logger` via `LogOutput` adapter, `research/02 §1.1`). |
| `connect_retry_interval` | `badoption.Duration` | `5s` (initial backoff, max `60s`) | Endpoint-level retry loop around `embed.Client.Start` (Section 4). |

**Never exposed:**
- `NoUserspace` is **never** exposed (`client/embed` always runs in userspace netstack mode in Design 1, `research/02 §2.3`).
- `DisableFirewall` is **never** exposed (`research/05 §5`).

### 2.2 Rejected `DialerOptions`

`client/embed` opens management, signal, relay, STUN/TURN, and WireGuard sockets directly through `nbnet` / OS sockets and has no custom dialer injection (`research/02 §7`, `research/01 §9.2`). Rather than silently ignoring unsupported options, `NewEndpoint` **must return a validation error** if any of the following are set in `DialerOptions`:
- `Detour != ""`
- `BindInterface != ""`
- `Inet4BindAddress != nil` or `Inet6BindAddress != nil`
- `RoutingMark != 0`
- `NetworkStrategy != 0` or `len(NetworkType) > 0`
- `DomainResolver != nil`

On macOS (`GOOS=darwin`) when `route.auto_detect_interface` is enabled, the endpoint may optionally call `nbnet.SetBoundInterface` on `InterfaceUpdated` so management/signal/relay-WS/ICE sockets avoid looping into the macOS `utun` (`research/02 §7`, `research/SYNTHESIS §5`). Relay-QUIC is not covered by `SetBoundInterface` on iOS; on iOS NECP handles loop prevention natively (`05-ios-integration.md`).

### 2.3 Single-instance guard

`client/embed` mutates process-global state: environment variables (`NB_USE_NETSTACK_MODE`, `NB_NETSTACK_SKIP_PROXY`, `NB_DNS_STATE_FILE`), global `logrus` output and level, wireguard-go `Performance` globals, and `nbnet` bound interface (`research/02 §1.1, §7`, `research/SYNTHESIS §5`).

Therefore, the `protocol/netbird` package maintains a package-level `activeInstance atomic.Bool` (or mutex-guarded singleton slot):
- `NewEndpoint` checks that no other `netbird` endpoint exists in the current `box.Box` (and `Start(StartStateInitialize)` claims the process-global lock, releasing it in the `scope.Add` cleanup).
- Attempting to configure two `netbird` endpoints returns an explicit error: `"only one netbird endpoint is supported per process"`.

## 3. Interfaces implemented and lifecycle by stage

### 3.1 Interface set (Design 1)

```go
var (
    _ adapter.Endpoint                   = (*Endpoint)(nil)
    _ adapter.OutboundWithPreferredRoutes = (*Endpoint)(nil)
    _ adapter.InterfaceUpdateListener    = (*Endpoint)(nil)
    _ dialer.PacketDialerWithDestination = (*Endpoint)(nil)
    _ adapter.NetBirdEndpoint            = (*Endpoint)(nil)
)
```

- Embeds `endpoint.Adapter` created with `endpoint.NewAdapter(C.TypeNetBird, tag, []string{N.NetworkTCP, N.NetworkUDP}, nil)`.
- `Network()` returns **`[tcp, udp]`** (deliberately omitting `icmp`; see `04-routing-and-isolation.md` for why listing `icmp` without `FlowOutbound` still produces fake local echo replies, `research/01 §3.2`).
- Does **not** implement `Close()`; all teardown is registered via `scope.Add(func() error)` during `Start` (`research/01 §1.1`, `sing-box: adapter/lifecycle.go:85-89`).
- Does **not** implement `FlowOutbound` / `tun.Port` in Design 1. If Design 2 is triggered ([ADR 0001](adr/0001-design1-vs-design2.md)), `port.go` adds `FlowOutbound` and `Network()` adds `icmp`.

### 3.2 Lifecycle stages (`box.go:546-662`, `research/01 §1.4`)

| Stage | Endpoint actions |
|---|---|
| `StartStateInitialize` | 1. Claim single-instance slot; register `scope.Add` to release it and stop the client on close.<br>2. Resolve `config_path` via `filemanager.BasePath(ctx, ...)` and create parent dir with mode `0700`.<br>3. Construct `embed.Options` (including fork `OSName`/`OSVersion` from `platformInterface` on iOS, `LogOutput` adapter to `logger`).<br>4. Note: `netbird` DNS transport binds to this endpoint during `StartStateInitialize` (mirroring `protocol/openconnect/dns_transport.go:69-117`). |
| `StartStateStart` | Called via OutboundManager (`adapter/outbound/manager.go:57-77`). On macOS (`!ios`) with `auto_detect_interface`, capture the current default interface and apply `nbnet.SetBoundInterface`. On iOS, no-op (NECP exempts NE sockets). Do **not** block on network I/O here. |
| `StartStatePostStart` | Launch `go e.runLoop(runCtx)` asynchronously. Register `scope.Add` cleanup that cancels `runCtx`, calls `client.Stop(stopCtx)` with a 5 s deadline, waits for `runLoop` to exit, and clears cached routing/DNS state. |
| `StartStateStarted` | No-op. |

**Why `client.Start` must be asynchronous in `StartStatePostStart`:** `embed.Client.Start(ctx)` blocks for 10–40 s if management is unreachable and up to 2 minutes on login backoff (`research/02 §1.2`). sing-box's `taskmonitor` only logs a warning and never aborts (`sing-box: common/taskmonitor/monitor.go:23-27`, `research/01` Open Q7). Blocking in `PostStart` would stall `StartStateStarted` and the iOS `NEPacketTunnelProvider.startTunnel` completion handler, preventing `ts` and `wg` from coming up. Instead, `DialContext` / `ListenPacket` return `E.New("NetBird is not ready yet")` while `!e.started.Load()`, matching `protocol/tailscale/endpoint.go:773-775` and `protocol/wireguard/endpoint.go:251-254`.

## 4. Async startup, retry, and state machine

```mermaid
sequenceDiagram
    participant Box as sing-box Box
    participant EP as netbird.Endpoint
    participant NB as embed.Client (fork)
    participant Mgmt as NetBird Mgmt/Signal
    participant UI as iOS App / Notification

    Box->>EP: Start(StartStatePostStart, scope)
    EP->>EP: spawn runLoop(runCtx)
    EP-->>Box: return nil (non-blocking; TUN/TS/WG proceed)

    loop Exponential backoff (5s .. 60s) until connected or permanent auth error
        EP->>NB: embed.New(opts) + client.Start(attemptCtx)
        NB->>Mgmt: gRPC dial + Login + Signal + Relay + engine.Start
        alt Success
            Mgmt-->>NB: Login OK + Sync stream open
            NB-->>EP: Start() returns nil
            EP->>EP: apply exit-node policy (D5), set started=true
            EP->>EP: initial sync decode -> rebuild Preferred* + notify DNS transport
            EP->>NB: SubscribeStatus() / watch netmap updates
        else Management unreachable (10-40s) or transient error
            Mgmt--xNB: timeout / unavailable
            NB-->>EP: error
            EP->>EP: state=Connecting(err), sleep backoff or wake on InterfaceUpdated
        else PermissionDenied (NeedsLogin / expired)
            Mgmt-->>NB: PermissionDenied
            NB-->>EP: permanent auth error
            EP->>EP: state=NeedsLogin, started=false
            EP->>UI: SendNotification(OPEN_URL / re-login) + emit status update
            EP->>EP: wait for Reauthenticate(newJWT) or runCtx.Done()
        end
    end
```

Key details of `runLoop`:
- **Wake on network change**: if `runLoop` is sleeping in backoff (for example, phone booted in airplane mode), `InterfaceUpdated` cancels the sleep timer and triggers an immediate retry.
- **Post-Start expiry**: once running, `embed`'s internal `ConnectClient.run` handles transient stream drops with its own 1 s..15 s backoff (`research/02 §1.2`). However, if management returns `PermissionDenied` ("peer login has expired"), `ConnectClient.run` terminates permanently and clears `c.engine` (`research/02 §1.2`). The fork's status subscription (`Patch 5`) delivers `StatusNeedsLogin` immediately to `runLoop`, which sets `started.Store(false)`, clears stale `Preferred*` routes (optional: keep overlay prefix or clear so traffic fails cleanly instead of hanging), fires the `SendNotification` prompt, and waits for a fresh registration / `Reauthenticate` trigger from the app.
- **Clean shutdown**: on `scope.Close()`, `runCtx` is canceled, `client.Stop` runs with a 5 s timeout, and `runLoop` exits before returning.

## 5. Data path (Design 1: L4)

### 5.1 `DialContext(ctx, network, destination)`

Follows `protocol/tailscale/endpoint.go:766-813` (`research/01 §2.5`):
1. Check `e.started.Load()`; if false, return `E.New("NetBird is not ready yet")`.
2. Capture `client := e.client.Load()` (atomic pointer; never read mutable struct fields unlocked).
3. Validate `network`: accept `tcp`, `tcp4`, `tcp6`, `udp`, `udp4`, `udp6`. Reject anything else.
4. If `destination.IsFqdn()`:
   - Resolve via `e.dnsRouter.Lookup(ctx, destination.Fqdn, e.queryOptions)` and dial with `N.DialSerial` (`research/01 §2.5`, `research/SYNTHESIS §5`).
   - Note: because sing-box DNS rules route NetBird domains to `nb-dns` (which forwards to `<lastIP>:53`), domain-route AllowedIPs are already installed by the time `DialSerial` dials the returned IP.
5. Normalize IP via `destination.Addr.Unmap()`.
6. Call `client.DialContext(ctx, network, netip.AddrPortFrom(addr, destination.Port).String())`.

### 5.2 `ListenPacket` and `ListenPacketWithDestination`

- `ListenPacketWithDestination(ctx, destination)` resolves a domain destination if needed, validates `e.started.Load()`, and calls `client.ListenUDP(":0")` (`research/02 §2.2`, `research/SYNTHESIS §5`).
- Note on NetBird's `ListenUDP`: in `client/embed`, `ListenUDP` binds the engine's **IPv4 overlay address only** (`research/02 §2.2`). For IPv6 UDP destinations, use connected UDP via `client.DialContext(ctx, "udp6", addrPort)` wrapped as a `net.PacketConn` adapter, or document IPv6 UDP limitation until verified in Phase 1.
- `ListenPacket(ctx, destination)` wraps `ListenPacketWithDestination` with destination NAT when a domain was resolved, mirroring `protocol/tailscale/endpoint.go:816-878` (`research/01 §2.5`).

### 5.3 Inbound policy

- `block_inbound` defaults to `true`. The endpoint registers **no** `ListenTCP`/`ListenUDP` inbound handlers feeding `router.RouteConnectionEx` in Design 1, making `nb` outbound-only by construction (`research/01 §3.2`).
- If inbound is ever enabled in a future extension (`block_inbound=false`), `client.IdentityForIP(srcAddr)` (`research/02 §1.1`) provides peer pubkey/FQDN attribution, and every inbound connection must set `metadata.Inbound = e.Tag()` and `metadata.InboundType = C.TypeNetBird` so the index-0 isolation rule applies (`04-routing-and-isolation.md`).

## 6. Sync handling, envelope decoding, and `Preferred*` sets

### 6.1 Receiving and decoding `NetworkMap`

NetBird clients advertise `HighestSyncMessageVersion = ComponentNetworkMap` by default (`research/SYNTHESIS §3`, `netbird: shared/management/client/grpc.go:1108-1113`). When the server honors it, `SyncResponse.Version == 1`, `SyncResponse.NetworkMap` is empty, and the payload sits in `SyncResponse.NetworkMapEnvelope` (`research/02 §3.1`).

Two paths exist for reading the decoded `*mgmProto.NetworkMap`:
- **Primary (with fork Patch 5)**: the fork exposes `LatestNetworkMap() (*mgmProto.NetworkMap, uint64, error)` (or pushes decoded maps via listener), reusing the engine's own `nbnetworkmap.EnvelopeToNetworkMap` pass (`netbird: client/internal/engine.go:1062-1090`).
- **Fallback (unpatched macOS CLI harness)**: poll `client.GetLatestSyncResponse()` every 5 s (skip if serial unchanged). If `resp.GetNetworkMap() != nil`, use it directly; if `resp.GetNetworkMapEnvelope() != nil`, decode using `github.com/netbirdio/netbird/shared/management/networkmap.EnvelopeToNetworkMap` (verified importable from outside NetBird: `netbird: shared/management/networkmap/envelope.go:43` is in `shared/`, not `internal/`, importing only `shared/management/proto` and `shared/management/types`).

### 6.2 Atomic `routeSnapshot` and `PreferredAddress` / `PreferredDomain`

On every new `NetworkMap.Serial`, build an immutable `routeSnapshot` off-lock and publish via `e.snapshot.Store(snap)`:

1. **Static IP set (`netipx.IPSet`)** (`research/05 §2.7`, `research/SYNTHESIS §5`):
   - **Overlay prefix(es)**: parse `PeerConfig.Address` (e.g., `100.92.17.5/16` -> `100.92.0.0/16`) and `PeerConfig.AddressV6` if valid (`Unmap()` every IP).
   - **Selected static routes**: iterate `NetworkMap.Routes` where `NetworkType` is IPv4 (`1`) or IPv6 (`2`), **excluding**:
     - everything if `disable_client_routes` is `true` (`research/05 §2.6`);
     - server routes where `Route.Peer == ownWgPubKey` and all members of that HA group (`research/05 §2.1`);
     - `0.0.0.0/0` and `::/0` exit-node routes unless `accept_exit_node=true` and that exit node is explicitly selected (**D5**);
     - any domain route (`NetworkType == 3`) and **explicitly reject/never insert `192.0.2.0/32`** (NetBird's placeholder prefix for domain routes, `research/05 §1.2`).
   - **Overlay DNS listener IP**: ensure `<lastIP>/32` (`broadcast - 1`) is always included (already inside the overlay prefix, verified explicitly).
   - Also store the per-peer overlay `/32` (and `/128`) set from `RemotePeers[].AllowedIps` for **D10** exact-IP collision detection against `ts` (`04-routing-and-isolation.md`).
2. **Dynamic domain-route IP set** (`sync.RWMutex`-protected or copy-on-write map keyed by domain route ID -> resolved `netip.Addr`s):
   - Populated by `nb-dns` whenever it observes A/AAAA answers from NetBird's resolver for a routed domain (`03-dns.md`).
   - Diffed per resolved name when `keepRoute == false`; accumulated until route removal when `keepRoute == true` (`research/05 §2.4`).
   - Pruned whenever a domain route disappears from `NetworkMap.Routes`.
3. **Domain matcher** (`PreferredDomain`):
   - Peer zone (`CustomZones` authoritative peer zone, e.g., `netbird.cloud` / `netbird.selfhosted` / custom `DNSDomain`).
   - User custom zones (`CustomZones[].Domain`).
   - Match-domain nameserver group domains (`NameServerGroups[].Domains` where `!Primary`).
   - Domain-route domains (`Routes[].Domains`, including `*.example.com` wildcards, punycode normalized).
   - Overlay reverse PTR zones (`in-addr.arpa` / `ip6.arpa` synthesized for overlay prefixes when custom zones exist, `research/05 §3.2`).
   - Primary NS root `.` **only** if `nb-dns` has `accept_default_resolvers=true` (Decision **D6**, `03-dns.md`).
4. **Notify DNS transport**: call `e.dnsTransport.UpdateConfig(...)` with the new resolver address (`<lastIP>:53`), domain matcher, domain-route table (`keepRoute` flags), search domains, and `ServiceEnable` flag.

`PreferredAddress(metadata, addr)`:
- `addr = addr.Unmap()`
- Returns `snap.staticIPs.Contains(addr) || e.dynamicDomainIPs.Contains(addr)`.

`PreferredDomain(metadata, domain)`:
- Returns `snap.domains.Match(domain)` (used by route rules `preferred_by: ["nb"]` on sniffed TLS SNI / HTTP Host or `Destination.Fqdn`).

### 6.3 Collision detection (Decision D10)

On every `routeSnapshot` update, query the `EndpointManager` for any `tailscale` endpoint (or inspect via `OutboundWithPreferredRoutes.PreferredAddress` for every NetBird peer `/32` and our own overlay IP). If an exact `/32` matches both `ts` and `nb`, emit a `WARN`-level log (`"IP collision between netbird and tailscale for <ip>; netbird rule precedence applies"`) and surface a non-fatal warning badge in `NetBirdEndpointStatus` (`04-routing-and-isolation.md`).

## 7. Daemon RPC surface for iOS UI and login

sing-box's existing Tailscale RPCs check `endpoint.Type() == C.TypeTailscale` (`sing-box: daemon/started_service.go:1263-1273, 1590`, `research/01 §2.7`). NetBird needs parallel interfaces and RPCs mirroring `adapter/tailscale.go` and `daemon/started_service.go:1573-1783`:

```go
// adapter/netbird.go
type NetBirdEndpoint interface {
    Endpoint
    StatusSnapshot() NetBirdEndpointStatus
    SubscribeStatus(ctx context.Context) (<-chan NetBirdEndpointStatus, error)
    SetExitNode(netID string) error
    TriggerReauth(ctx context.Context, jwtToken string) error
    Logout(ctx context.Context) error
}

type NetBirdEndpointStatus struct {
    Tag              string
    State            string // "Idle", "Connecting", "Connected", "NeedsLogin", "Error"
    ManagementURL    string
    LocalIPv4        string
    LocalIPv6        string
    FQDN             string
    ConnectedPeers   int
    TotalPeers       int
    SelectedExitNode string
    SessionExpiresAt *time.Time
    CollisionWarning string
    LastError        string
}
```

Corresponding RPCs in `daemon/started_service.proto` (under existing `service StartedService` in `package daemon;`):
- `rpc SubscribeNetBirdStatus(google.protobuf.Empty) returns (stream NetBirdStatusUpdate) {}`
- `rpc SetNetBirdExitNode(SetNetBirdExitNodeRequest) returns (google.protobuf.Empty) {}`
- `rpc NetBirdSubmitJWT(NetBirdSubmitJWTRequest) returns (google.protobuf.Empty) {}` (hands a fresh single-use JWT from the containing app after SSO login to trigger `ExtendAuthSession` or restart `embed.Client` with `JWTToken`, `06-auth-identity-and-policy.md`)
- `rpc NetBirdLogout(NetBirdLogoutRequest) returns (google.protobuf.Empty) {}`

`SendNotification` (`adapter/platform.go`) is reused directly with a dedicated `Identifier: "netbird-authentication"` and `OpenURL` deep link into the containing app's NetBird login view (`05-ios-integration.md`).

## 8. Failure modes

| Failure mode | Endpoint behavior |
|---|---|
| **Management unreachable at startup** | `embed.Client.Start` fails after ~10–40 s (`research/02 §1.2`). Because `PostStart` runs `runLoop` asynchronously, sing-box, TUN, `ts`, and `wg` still start normally. `nb` stays in `State="Connecting"`, retries with exponential backoff (5 s -> 60 s), and wakes immediately on `InterfaceUpdated`. Dials to `nb` return `"NetBird is not ready yet"`. |
| **Login expires (SSO)** | Management returns `PermissionDenied` (`research/02 §1.2`, `research/05 §6`). Fork status listener emits `StatusNeedsLogin`; `runLoop` sets `started=false`, posts an iOS `UNNotification` (`OPEN_URL` to app login), updates `SubscribeNetBirdStatus`, and halts retry until the app submits a new JWT via `NetBirdSubmitJWT` (or restarts with updated App Group config). |
| **Network changes (Wi-Fi <-> cellular, wake)** | sing-box `NetworkManager.ResetNetwork` invokes `InterfaceUpdated(ctx)` (`research/01 §1.1, §9.2`). Endpoint forwards to fork `NotifyNetworkChange()` / `SetNetworkAvailable(true)` (Patch 4), sweeping stale gRPC/relay connections and waking any startup backoff. On macOS dev harness, also updates `nbnet.SetBoundInterface`. |
| **Memory pressure (iOS critical)** | sing-box `oom-killer` closes idle connections (`research/01 §9.3`). NetBird's internal gVisor stack cannot directly consume `oomkiller.MemoryPressure`, so `nb` relies on `lazy_connection` (fewer ICE agents), disk-backed `syncstore`, mobile conntrack limits, D4 footprint tags, and optional `PreallocatedBuffersPerPool` capping. If `SetKeepIdleConnections(false)` is added via `OnDemandEndpoint`, `nb` can tear down idle state. |
| **Netmap changes mid-connection** | `routeSnapshot` swaps atomically without holding locks across I/O. Existing TCP/UDP sockets already opened via `client.DialContext` stay alive if WireGuard still permits the peer/prefix; if the peer or route was revoked by management, WireGuard drops subsequent packets and the connection times out cleanly. Removed domain routes purge their entries from `dynamicDomainIPs`. |
| **Same IP in both `ts` and `nb`** | Longest-prefix matching separates non-identical IPs inside `100.64.0.0/10`. For an identical `/32`, sync detects the overlap, logs `WARN`, sets `CollisionWarning` in status, and rule ordering (`nb` before `ts`) lets `nb` win per **D10** (`04-routing-and-isolation.md`). |
