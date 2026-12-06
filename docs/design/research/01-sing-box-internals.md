# 01 — sing-box internals relevant to a `netbird` endpoint

Source: `sing-box checkout` at tag `v1.15.0-alpha.17` (commit `fcb5e9cd7`), read-only.
Module caches read: `sing-tun v0.9.7-0.20261206005929-95b95fdbf4fc`, `sing v0.9.7-0.20261206004715-de294b3b5cc2`,
`sagernet/tailscale v1.106.3-sing-box-1.15-mod.1` (all under `~/go/pkg/mod`).
App shell: `sing-box-for-apple checkout` (HEAD `09a1dae`).

Tags: **VERIFIED** = read in code (file:line), **DOCS** = docs in the repo or on the site, **INFERRED** = my reasoning, not directly shown in code.
Paths are relative to the sing-box repo unless prefixed (`sing-tun/…`, `tailscale-fork/…`, `apple/…`).

Two facts up front, because they change the earlier assumptions:

* **This version contains no gVisor.** Commit `2090affeb` ("Remove dependency on gVisor") switched TUN, the Tailscale netstack, OpenVPN and OpenConnect to sing-tun's own Go TCP/IP stack (`tun.Go`). The gVisor stack builds only with `with_gvisor` (`sing-tun/stack_gvisor_*.go:1`), and the libbox build doesn't set that tag. VERIFIED (see §6). NetBird `embed` would bring `gvisor.dev/gvisor` back into the Network Extension.
* **The "direct L3" interface is now `adapter.FlowOutbound`** (`tun.Port` + `PreMatchFlow`), not `DirectRouteOutbound`. No symbol named `DirectRoute*` exists in the tree (grep finds nothing). VERIFIED.

---

## 1. Endpoint abstraction

### 1.1 Interfaces (VERIFIED)

`adapter/endpoint.go:10-35`
```go
type Endpoint interface {
    Lifecycle            // Start(stage StartStage, scope *Scope) error
    Type() string
    Tag() string
    Outbound             // Type, Tag, Network() []string, Dependencies() []string, N.Dialer
    IsEndpoint()
}
type OnDemandEndpoint interface { Endpoint; OnDemand() bool; SetKeepIdleConnections(keep bool) }
type EndpointRegistry interface { option.EndpointOptionsRegistry; Create(ctx, router, logger, tag, endpointType string, options any) (Endpoint, error) }
type EndpointManager interface { Lifecycle; StartEndpoint(Endpoint) error; Endpoints() []Endpoint; Get(tag) (Endpoint, bool); Create(...) error }
```
`adapter/outbound.go:15-38`. `N.Dialer` is `DialContext(ctx, network string, destination M.Socksaddr) (net.Conn, error)` and `ListenPacket(ctx, destination M.Socksaddr) (net.PacketConn, error)` (`sing/common/network/dialer.go:11-14`).
```go
type OutboundWithPreferredRoutes interface { Outbound
    PreferredDomain(metadata *InboundContext, domain string) bool
    PreferredAddress(metadata *InboundContext, address netip.Addr) bool }
type OutboundWithMultiplex interface { Outbound; MultiplexEnabled() bool }
type FlowOutbound interface { Outbound; tun.Port; PreMatchFlow(network string, destination netip.Addr) PreMatchAction }
```
Optional interfaces endpoints implement:
* `adapter.InterfaceUpdateListener { InterfaceUpdated(ctx) }` (`adapter/network.go:57-59`). `NetworkManager.ResetNetwork` calls it on every endpoint (`route/network.go:501-511`).
* `adapter.Referrer { References() (outbounds, dnsServers []string) }` (`adapter/outbound.go:58-60`). The reference manager uses it for on-demand idling (`route/reference.go:177-201`).
* `dialer.PacketDialerWithDestination { ListenPacketWithDestination(ctx, dest) (net.PacketConn, netip.Addr, error) }` (`common/dialer/dialer.go:154-156`). The connection manager prefers it for UDP (`route/conn.go:234-235`).
* Inbound-side handlers. There's no "Inbound" interface for endpoints. They implement `N.TCPConnectionHandlerEx` / `N.UDPConnectionHandlerEx` (`NewConnectionEx` / `NewPacketConnectionEx`, `sing/common/network/conn.go:105-140`) and call `router.RouteConnectionEx` / `RoutePacketConnectionEx` themselves.

**No `Close()` exists in the interface.** Teardown is registered with `scope.Add(func() error)` during `Start`. The scope runs cleanups in reverse order on close (`adapter/lifecycle.go:85-89, 128-142`).

### 1.2 `endpoint.Adapter` (VERIFIED, `adapter/endpoint/adapter.go`)
Embeddable struct with `Type/Tag/Network/Dependencies/IsEndpoint` (`:29-46`). Two constructors:
* `NewAdapter(type, tag, network []string, dependencies []string)` (`:12-19`)
* `NewAdapterWithDialerOptions(type, tag, network, option.DialerOptions)` sets `dependencies=[detour]` (`:21-27`)

`Network()` is significant. The router refuses a network the endpoint doesn't list: `"ICMP is not supported by outbound"` (`route/route.go:188-190`).

### 1.3 Registry and manager (VERIFIED)
* `endpoint.Register[Options](registry, type, ConstructorFunc[Options])` (`adapter/endpoint/registry.go:15-27`). `ConstructorFunc` is `func(ctx, router adapter.Router, logger log.ContextLogger, tag string, options T) (adapter.Endpoint, error)`.
* `include.EndpointRegistry()` registers wireguard, openconnect, openvpn, masque and tailscale (`include/registry.go:113-123`).
* `box.New` creates endpoints from `options.Endpoints` **before** inbounds. Each gets a ctx with `InboundContext{Outbound: tag}` (marked `// TODO: remove this`) and a logger named `endpoint/<type>[<tag>]` (`box.go:282-307`).
* `endpoint.Manager.Start` stores the scope at Initialize, **skips `StartStateStart`**, and runs other stages over all endpoints (`adapter/endpoint/manager.go:29-46`). In the Start stage, the **outbound manager** starts endpoints in dependency-sorted order with other outbounds through `StartEndpoint` (`adapter/outbound/manager.go:57-77`; sort at `:92-141`).

### 1.4 Stage order (VERIFIED, `box.go:546-662`)
| Stage | Box order | What endpoints do here |
|---|---|---|
| `StartStateInitialize` (`preStart`, `:567-581`) | http-client, network, dns-transport, dns-router, connection, router, outbound, **endpoint**, cert-provider, inbound, service | TS: set `NetstackMemoryPressure`, mkdir state/taildrop dirs, set `PeerDNSQueryHandler` (`protocol/tailscale/endpoint.go:255-267`). WG: `endpoint.Initialize(oomkiller.MemoryPressure)`, `scope.Add(Close)` (`protocol/wireguard/endpoint.go:147-152`). DNS transports (tailscale/openconnect) bind to their endpoint here (`protocol/tailscale/dns_transport.go:83-117`). |
| `StartStateStart` part 1 (`preStart`, `:583-591`) | **outbound (+endpoints, sorted)**, dns-transport, network, connection, http-client, router, dns-router | TS `start()`: system binding, optional system TUN (`endpoint.go:276-330`). WG: `endpoint.Start(false)` (`wireguard/endpoint.go:153-154`). |
| `StartStateStart` part 2 (`start`, `:616-624`) | endpoint (no-op, see §1.3), cert-provider, **inbound (TUN)**, service | — |
| `StartStatePostStart` (`:625-639`) | outbound, network, dns-transport, dns-router, connection, router, **endpoint**, cert, inbound, service | TS `postStart()`: `tsnet.Server.Start()`, export LocalBackend/engine/stack, editPrefs, `go watchState` (`endpoint.go:332-401`). WG: `endpoint.Start(true)`, `started=true` (`wireguard/endpoint.go:155-166`). |
| `StartStateStarted` (`:644-658`) | all | nothing in TS/WG |

INFERRED design point: **the TUN inbound starts before the overlays connect** (PostStart). A netbird endpoint whose `embed.Client.Start(ctx)` blocks until the engine is up should run that call in PostStart, or in a goroutine with a `started` atomic. That's the TS/WG pattern: they return `"... is not ready yet"` from `DialContext` until started (`endpoint.go:773-775`, `wireguard/endpoint.go:251-254`). The box start monitor uses `C.StartTimeout` per stage (`adapter/lifecycle.go:117`).

### 1.5 Minimum method set for `netbird.Endpoint` (VERIFIED signatures)
```go
type Endpoint struct { endpoint.Adapter; ... }                        // Type/Tag/Network/Dependencies/IsEndpoint
func (e *Endpoint) Start(stage adapter.StartStage, scope *adapter.Scope) error
func (e *Endpoint) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error)
func (e *Endpoint) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error)
// recommended:
func (e *Endpoint) ListenPacketWithDestination(ctx context.Context, destination M.Socksaddr) (net.PacketConn, netip.Addr, error)
func (e *Endpoint) PreferredDomain(metadata *adapter.InboundContext, domain string) bool
func (e *Endpoint) PreferredAddress(metadata *adapter.InboundContext, address netip.Addr) bool
func (e *Endpoint) InterfaceUpdated(ctx context.Context)
func (e *Endpoint) References() ([]string, []string)                  // if detour supported
func (e *Endpoint) OnDemand() bool; SetKeepIdleConnections(keep bool) // optional
// only if L3 is possible (it is NOT with embed): tun.Port + PreMatchFlow + JudgeFlow/NewDNSPacket
```

---

## 2. Tailscale endpoint (`protocol/tailscale`)

### 2.1 File layout and LOC (VERIFIED, `wc -l`)
| File | LOC | Role |
|---|---|---|
| endpoint.go | 1056 | struct, constructor, lifecycle, dial/listen, inbound handlers, preferred routes, reconfig, login |
| taildrop.go | 1058 | Taildrop receive |
| tailcat_node.go | 639 | "tailcat" inbound/outbound (separate feature) |
| dns_transport.go | 627 | `tailscale` DNS server type |
| tailcat_outbound.go / tailcat_inbound.go | 438 / 249 | tailcat |
| taildrop_send.go | 204 | Taildrop send |
| status.go | 203 | `SubscribeTailscaleStatus` (libbox status stream) |
| tailcat_derp.go / tailcat_disco.go / tailcat_key.go | 181 / 101 / 74 | tailcat |
| tun_device_unix.go / tun_device_windows.go | 160 / 136 | `system_interface` TUN adapter |
| port.go | 155 | `tun.Port` / flow (L3) implementation |
| system_binding.go | 149 | socket control / default route hooks |
| certificate_provider.go / certificate.go | 98 / 22 | TLS certs |
| ping.go | 56 | disco ping |
| hostinfo_tvos.go / platform_tvos.go | 16 / 9 | tvOS flags |
| tailssh/ (21 files) | 3141 | SSH server |
| **total (top-level)** | **5631** | |

All files carry `//go:build with_tailscale` (e.g. `endpoint.go:1`).

### 2.2 Struct (VERIFIED, `endpoint.go:79-130`)
Key fields: `endpoint.Adapter`, `ctx`, `router`, `logger`, `queryOptions adapter.DNSQueryOptions`, `dnsRouter`, `network adapter.NetworkManager`, `platformInterface`, `detour`, `binding systemBinding`, `server *tsnet.Server`, `stack *tun.Go`, `returnPath tun.Return`, `wgEngine`, `onReconfigHook` (the DNS transport's slot) / `sshReconfigHook`, cached `cfg/routerCfg/dnsCfg`, `domains atomic.Pointer[tailnetDomains]`, prefs fields, `localBackend atomic.Pointer`, on-demand suspend state, `systemInterface*`, `keyAuth`, `started atomic.Bool`, `systemDialer`.
Interface assertions: `OutboundWithPreferredRoutes, InterfaceUpdateListener, Referrer, OutboundWithMultiplex, OnDemandEndpoint, PacketDialerWithDestination, tun.Port` (`:61-69`). `TailscaleEndpoint` is asserted in `status.go:15`.

### 2.3 tsnet configuration (VERIFIED, `endpoint.go:132-244`; fork fields at `tailscale-fork/tsnet/tsnet.go:365-382`)
* **State dir.** `options.StateDirectory`, default `"tailscale"`, resolved with `filemanager.BasePath(ctx, os.ExpandEnv(...))` and then `Abs` (`:133-136, 150-151`). Created with mode 0700 at Initialize (`:257`).
* **Hostname.** option, else `platformInterface.TailscaleHostname()`, else `os.Hostname()`, else `"sing-box"` (`:138-149`). On iOS the app returns `Device.current.safeDescription` (`apple/Library/Network/ExtensionPlatformInterface.swift:780-786`).
* **Dialer.** `dialer.NewWithOptions(dialer.Options{Context, Options: options.DialerOptions, RemoteIsDomain: true, ResolverOnDetour: true, NewDialer: true})` (`:166-175`), wrapped in a logging `endpointDialer` (`:208, 988-1006`). Without `detour`, this is a `DefaultDialer`, not a router path (`common/dialer/dialer.go:46-60`).
* **LookupHook.** `dnsRouter.Lookup(ctx, host, dialerQueryOptions)`. Tailscale's control-plane DNS goes through sing-box DNS rules (`:209-211`).
* **HTTPClient.** Custom `http.Transport` whose `DialContext` uses the outbound dialer, with TLS `RootCAs: adapter.RootPoolFromContext(ctx)` and `Time: ntp.TimeFuncFromContext(ctx)`. That's the only NTP hook (`:213-224`).
* **DNS.** `&dnsConfigurtor{}` is a no-op OS configurator with `SupportsSplitDNS() = true` (`:212, 1008-1027`).
* **NetstackHandler.** The endpoint itself (a `singtun.Handler`) (`:242`).
* **Socket hooks** (Start stage): `ControlFunc`, `ListenPacketFunc`, `DefaultRouteFunc` from `newSystemBinding` (`:277-284`). See §9.
* **Memory.** `NetstackMemoryPressure = oomkiller.MemoryPressure(ctx)` (`:256`).
* **Optional `system_interface`.** Real TUN via `tun.New` and a `systemDialer` bound to it (`:285-328`).
* **Extra fork hooks.** `PeerDNSQueryHandler` (peer DNS for exit-node use) goes to `dnsRouter.Exchange` with `Inbound=tag` (`:267, 1029-1056`).

### 2.4 The stack and how inbound traffic reaches the router (VERIFIED)
* The tailnet netstack is **sing-tun's `tun.Go`**. `t.stack = t.server.ExportNetstack().ExportIPStack()` (`endpoint.go:365`) and `func (ns *Impl) ExportIPStack() *tun.Go` (`tailscale-fork/wgengine/netstack/netstack_export.go:5`). The fork imports no gVisor package (grep of `tailscale-fork` finds only `misc/bumpdeps`).
* The netstack calls back into the endpoint as a `tun.Handler` (`sing-tun/tun.go:22-27`): `JudgeFlow`, `NewDNSPacket`, `NewConnectionEx`, `NewPacketConnectionEx`.
* **`JudgeFlow`** (`port.go:46-82`):
  1. A destination that is the node's own TS address goes to `ActionAccept` with a system interface, otherwise to `adapter.JudgeHostFlow` (L3-forwarded into the host TUN port, **without consulting route rules**) (`:47-53`; `adapter/host.go:16-47`).
  2. Tailscale packet filter (ACL) check, giving Drop/Reject (`:54-80`).
  3. `adapter.JudgeFlow(router, InboundContext{Inbound: tag, InboundType: "tailscale"}, ...)` runs `router.PreMatch` (`:81`; `adapter/router.go:51-94`).
* **TCP/UDP (L4).** If `PreMatch` returns Continue/Accept, the Go stack terminates the flow and calls `NewConnectionEx` / `NewPacketConnectionEx`. These set `metadata.Inbound = tag`, `InboundType = "tailscale"`, unmap 4via6, and rewrite the node's own TS IP to `127.0.0.1`/`::1`, then call `router.RouteConnectionEx` / `RoutePacketConnectionEx` (`endpoint.go:880-931`).
* **ICMP.** No separate forwarder exists. ICMP echo goes through the same `JudgeFlow` with network `icmp` (ports zeroed, `adapter/router.go:59-62`). If the chosen outbound is a `FlowOutbound`, packets are forwarded at L3. Otherwise the stack answers the echo locally (see §3).
* **DNS packets** hijacked inside the stack: `NewDNSPacket` calls `router.HijackDNSPacket` with Inbound=tag, which skips route rules and goes to the DNS router (`port.go:84-95`; `route/dns.go:48-66`).

### 2.5 Outbound: DialContext / ListenPacket (VERIFIED, `endpoint.go:766-878`)
* Waits for `started` and resumes if on-demand suspended (`:773-779`).
* A domain destination resolves through `dnsRouter.Lookup` and then `N.DialSerial` (`:780-786`).
* With a system interface, it uses `systemDialer` (`:787-789`).
* Otherwise the source is the TS IPv4/IPv6 address, then `stack.DialTCP(ctx, local, dest)` or `stack.DialUDP(...)` (`:790-813`).
* `ListenPacketWithDestination` uses `stack.ListenUDP(local:0)`, wraps it in `iponly.NewPacketConn`, and returns the resolved address. `ListenPacket` adds a NAT wrapper when a domain was resolved (`:816-878`).
* `MultiplexEnabled() = true` (`:615-617`).

### 2.6 onReconfig → routes/domains → Preferred* (VERIFIED)
* The fork's engine calls `SetOnReconfigListener(t.onReconfig)` in PostStart (`endpoint.go:361-363`).
* `onReconfig(cfg *wgcfg.Config, routerCfg *router.Config, dnsCfg *tsDNS.Config)` always calls the SSH hook first, then short-circuits on DeepEqual. It stores the configs, builds `tailnetDomains` from `dnsCfg` (hosts, search domains, local vs forwarded route suffixes), stores them atomically, and calls `onReconfigHook` (the DNS transport) (`:961-986`; `dns_transport.go:318-347`).
* **`PreferredDomain`**: true if the name is a search domain, or `domains.match(magicHosts, …)` (route suffix / hosts / MagicDNS / search-domain expansion for single-label names) (`endpoint.go:933-947`; `dns_transport.go:349-390`).
* **`PreferredAddress`**: `LocalBackend.PeerForIP(addr)` with `!peer.IsSelf && peer.Route.Bits() > 0` (`endpoint.go:949-955`). This uses the live peer/route table, not the `routePrefixes` that the DNS transport computes (those are only for the DNS dialer, §5).
* For comparison, WireGuard: `PreferredDomain` is always false and `PreferredAddress` is `endpoint.Lookup(addr) != nil` (allowed-IPs) (`protocol/wireguard/endpoint.go:361-370`).

### 2.7 Login / auth URL / reauthentication (VERIFIED)
* **`watchState`** goroutine (`endpoint.go:403-477`) watches the IPN bus. When `status.AuthURL` changes and is non-empty, it logs `"Waiting for authentication: <url>"`. If `platformInterface.UsePlatformNotification()`, it also calls `SendNotification(&adapter.Notification{Identifier: "tailscale-authentication", TypeID: 10, Title: "Tailscale Authentication", Body: ..., OpenURL: authURL})` (`:431-447`). It also applies the exit node once Running and handles the on-demand suspend.
* **Status to the UI.** `SubscribeTailscaleStatus` (`status.go:17-80+`) emits `adapter.TailscaleEndpointStatus{BackendState, AuthURL, ...}` (`adapter/tailscale.go:54-68`). The daemon streams it over gRPC (`daemon/started_service.go:1573-1625`) to libbox/Swift.
* **`Logout`** (`endpoint.go:572-602`): `LocalClient().Logout`, then `localBackend.Start` with fresh prefs, `editPrefs`, `StartLoginInteractive` to obtain a new URL.
* **`Reauthenticate`** (commit `86fd8106e`, "Add Tailscale reauthentication"): `localBackend.StartLoginInteractive(ctx)` without logout (`endpoint.go:604-613`). The path is Swift `TailscaleStatusViewModel.reauthenticate` (`apple/ApplicationLibrary/Views/Tools/TailscaleStatusViewModel.swift:141-143`), then `libbox.CommandClient.TailscaleReauthenticate` (`experimental/libbox/command_client.go:1125`), then gRPC `StartedService.TailscaleReauthenticate` (`daemon/started_service.go:1766-1783`), then `adapter.TailscaleEndpoint.Reauthenticate` (`adapter/tailscale.go:14`).
* The daemon resolves endpoints for these RPCs by **`endpoint.Type() == C.TypeTailscale`** (`daemon/started_service.go:1263-1273, 1590`). A netbird endpoint needs its own adapter interface, RPCs and proto messages; it can't reuse these.

---

## 3. L3/TUN → endpoint forwarding, and what a pure-L4 endpoint loses

### 3.1 Mechanism: `FlowOutbound` + `router.PreMatch` (VERIFIED)
1. The TUN inbound is a `tun.Handler`. `Inbound.JudgeFlow` calls `adapter.JudgeFlow(router, InboundContext{Inbound: tunTag, InboundType: "tun"}, …)` (`protocol/tun/inbound.go:604-611`).
2. `Router.PreMatch` evaluates route rules with `metadata.PreMatch = true` (`route/route.go:336-442`). A `route` action calls `preMatchFlow` (`:399`, `:464-552`).
3. `preMatchFlow` resolves groups (`resolveOutbound`, which needs the endpoint's `Network()` to include the network), then type-asserts **`adapter.FlowOutbound`**. If the outbound **isn't** one, it returns `PreMatchContinue` (`:476-484`). If it is, it returns `PreMatchFlow`. A domain destination is only allowed with FakeIP plus a prior `resolve` (`:503-526`).
4. `adapter.JudgeFlow` turns that into `tun.FlowVerdict{Action: ActionFlow, Port: outbound.(tun.Port)}` (`adapter/router.go:64-78`). sing-tun then sends raw IP packets to `Port.WritePackets` and receives replies through `AttachReturn` (`sing-tun/flow.go:58-64, 106-109`).
5. If any endpoint or outbound is a FlowOutbound, the TUN enables GSO (Linux) or `EXP_MultiPendingPackets` (Darwin) when not using the platform interface (`protocol/tun/inbound.go:343-366`). On iOS `usePlatformInterface` is true, so this doesn't apply.

`tun.Port` (`sing-tun/flow.go:58-64`):
```go
type Port interface {
    PortAddresses() (v4 netip.Addr, v6 netip.Addr)
    PortMTU() uint32
    AttachReturn(returnPath Return) error
    DetachReturn(returnPath Return) error
    WritePackets(packets [][]byte) error
}
```
* **TS**: `WritePackets` calls `wgEngine.InputPackets`. Unmatched packets get an ICMP "no route" built back via the return path (`protocol/tailscale/port.go:123-155`). `PreMatchFlow` always returns `PreMatchFlow` (`:21-23`).
* **WG**: same shape (`protocol/wireguard/endpoint.go:202-256`).
* **Also FlowOutbound**: direct, bridge, masque, openvpn, openconnect (`grep` results: `protocol/direct/outbound.go:37`, `protocol/openconnect/client.go:40`, …).

### 3.2 What a pure-L4 netbird endpoint loses (VERIFIED + INFERRED)
* **TCP/UDP still work** (VERIFIED). PreMatch returns Continue, the TUN Go stack terminates the flow, and the normal router path calls `outbound.DialContext` / `ListenPacket(WithDestination)` (`route/route.go:68-173, 237-334`; `route/conn.go:234`). The cost is per-connection L4 termination twice: once in sing-tun, once inside NetBird's netstack. PMTU and TCP options aren't end-to-end. INFERRED.
* **ICMP echo is answered locally with a fake reply** (VERIFIED). With `Network() = [tcp, udp]`, `resolveOutbound(..., "icmp")` fails, giving PreMatch Continue, which becomes `ActionAccept` (`route/route.go:476-479`; `adapter/router.go:91-92`). The Go stack's `demuxL4` then calls `answerEcho`, which rewrites the request into an echo reply (`sing-tun/stack_go_engine.go:822-834, 1124-1146`). **`ping <netbird-peer>` always "succeeds", even when the peer is down.** If you list `icmp` in `Network()` without being a FlowOutbound, the result is the same (Continue). Mitigation: a route rule `{"network":"icmp","ip_cidr":[<netbird ranges>],"action":"reject"}`. That gives `PreMatchReject` (`route/route.go:417-425`) and an ICMP error instead of a lie. Don't use `"method":"reply"`: `Error()` returns nil for it (`route/rule/rule_action.go:431-432`), and nil plus ICMP gives Continue (`route/route.go:419-421`).
* **No ICMP errors or PMTU** from the overlay back to the app. **No traceroute, no other IP protocols** (anything other than TCP/UDP/ICMP is `ActionAccept`, `adapter/router.go:52-55`). INFERRED.
* **No inbound "accept-all".** TS/WG receive peer-initiated flows through `tun.Handler.JudgeFlow` and `NewConnectionEx`. `embed` only offers `ListenTCP/ListenUDP` on specific addresses (per the handoff, not checked here). A netbird endpoint is therefore effectively outbound-only unless it binds explicit listeners. INFERRED; this works in favour of isolation.
* **FakeIP + L3** doesn't apply. The L4 path handles FakeIP domains through the normal router and `DialContext` with a domain destination. INFERRED from `route/route.go:503-505`.

---

## 4. Routing: `preferred_by`, the `inbound` match, and the isolation rule

### 4.1 `preferred_by` (VERIFIED)
It exists in **both** route rules and DNS rules, with **different targets**:
* **Route rules**: `option.RawDefaultRule.PreferredBy` (`option/rule.go:180`), giving `NewPreferredByItem` (`route/rule/rule_default.go:281-282`). At `Start()` it looks up each tag through the **OutboundManager**, which finds endpoints via `endpoint.Get` (`adapter/outbound/manager.go:149-157`). It requires `adapter.OutboundWithPreferredRoutes`, else it errors with `"outbound type does not support preferred routes"` (`route/rule/rule_item_preferred_by.go:28-42`). `Match`: it checks `PreferredDomain` against `metadata.Domain` (sniffed) or `Destination.Fqdn`, then `PreferredAddress` against `Destination.Addr` and every entry of `metadata.DestinationAddresses` (after a `resolve` action) (`:44-75`). DOCS since 1.13.0: tailscale matches MagicDNS plus peers' allowed IPs, wireguard matches allowed IPs (`docs/configuration/route/rule.md:477-487`).
* **DNS rules**: `option/rule_dns.go:175` gives `NewPreferredByDNSItem` (`route/rule/rule_dns.go:375-376`). The tags here are **DNS server tags**, not endpoints. It requires `adapter.DNSTransportWithPreferredDomain { PreferredDomain(domain string) bool }` (`adapter/dns.go:73-76`; `route/rule/rule_item_preferred_by_dns.go:30-63`). DOCS since 1.14.0: tailscale, openconnect, local, mdns, hosts (`docs/configuration/dns/rule.md:538-550`).
* It also works in PreMatch (L3 path) because PreMatch runs the same rules (`route/route.go:345-349`).

### 4.2 Which inbound tag endpoint-originated traffic carries (VERIFIED)
| Path | `metadata.Inbound` | `InboundType` | cite |
|---|---|---|---|
| TS L4 inbound from peer | endpoint tag | `"tailscale"` | `protocol/tailscale/endpoint.go:883-884, 907-908` |
| TS L3 / pre-match from peer | endpoint tag | `"tailscale"` | `protocol/tailscale/port.go:81` |
| TS DNS packet hijack / peer DNS query | endpoint tag | `"tailscale"` | `port.go:87-88`; `endpoint.go:1043-1044` |
| WG L4 / L3 / DNS | endpoint tag | `"wireguard"` | `protocol/wireguard/endpoint.go:235, 241-242, 260-261, 282-283` |
| TUN | TUN tag | `"tun"` | `protocol/tun/inbound.go:611` |

The `inbound` rule item matches `metadata.Inbound` only (`route/rule/rule_item_inbound.go:25-27`). Endpoint tags are valid values: the `reference:"inbound"` struct tag is used only by the schema generator (`schema/generator.go:242`), and nothing validates it at runtime (grep). There's no `inbound_type` rule item (grep of `option/rule*.go`). Route rules have **no `outbound` match item**. The DNS rule `outbound` item is deprecated (`route/rule/rule_item_outbound.go:20-21`).

### 4.3 Isolation rule (for this version)
Goal: anything that entered via `ts`, `nb` or `wg` is never routed anywhere, including another endpoint. On an iPhone none of the overlays needs to reach a service hosted on the phone, so **reject all endpoint-ingress**:

```json
{
  "dns": {
    "rules": [
      { "inbound": ["ts", "nb", "wg"], "action": "reject" }
    ]
  },
  "route": {
    "rules": [
      { "inbound": ["ts", "nb", "wg"], "action": "reject", "method": "drop" },
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      { "network": "icmp", "ip_cidr": ["<netbird overlay + routed prefixes>"], "action": "reject" },
      { "preferred_by": ["nb"], "action": "route", "outbound": "nb" },
      { "preferred_by": ["ts"], "action": "route", "outbound": "ts" },
      { "preferred_by": ["wg"], "action": "route", "outbound": "wg" }
    ],
    "final": "direct",
    "auto_detect_interface": true
  }
}
```
Rule actions and fields are VERIFIED: `reject` with `method: default|drop|reply` and `no_drop` (`option/rule_action.go:264-265`); route actions `route, route-options, bypass, reject, hijack-dns, sniff, resolve` (`:19`); DNS actions `route, evaluate, respond, route-options, reject, predefined` (`:93`). The JSON as a whole is INFERRED and hasn't been run. `preferred_by: ["nb"]` only works if netbird implements `OutboundWithPreferredRoutes` (§4.1).

Pitfalls:
1. **Ordering.** The isolation rule must be **index 0**. Rules are first-match (`route/route.go:345-441`). A `hijack-dns` placed earlier would let a tailnet peer send DNS through *your* DNS rules, which could resolve company names through the `netbird` DNS server. An `ip_cidr → nb` rule placed earlier would forward ts-peer traffic into NetBird. `sniff` and `resolve` don't terminate the rule chain, but they run DNS lookups and protocol sniffing for hostile traffic, so put them after the isolation rule.
2. **`route.final`** applies when no rule matches. If `final` were an endpoint, unmatched ingress would go there. The explicit reject covers this.
3. **Host flows bypass rules.** A peer packet addressed to the endpoint's **own** overlay IP goes to `adapter.JudgeHostFlow` *before* `adapter.JudgeFlow`. It's L3-forwarded into the host TUN port with no rule evaluation (`protocol/tailscale/port.go:47-53`; `protocol/wireguard/endpoint.go:227-233`; `adapter/host.go:16-47`; host port registered by the TUN at `protocol/tun/inbound.go:542-544`). This reaches iOS host sockets only, not another overlay, so it doesn't break the overlay-to-overlay invariant. But **the `inbound` reject doesn't cover it.** VERIFIED. Whether iOS delivers such packets to local listeners is INFERRED.
4. **Endpoint control traffic isn't routed.** TS/WG control-plane, DERP and WG UDP use their own `dialer.NewWithOptions` (DefaultDialer, or a fixed `detour` outbound), not route rules (`common/dialer/dialer.go:46-60`). So isolation rules neither block nor need to allow them. The same holds for NetBird `embed`, which uses raw OS sockets (§9).
5. **DNS transport dialers bypass rules.** The `tailscale` DNS server's `DNSDialer` sends resolver traffic straight to `endpoint.DialContext` when the server IP is in the tailnet route prefixes (`protocol/tailscale/dns_transport.go:587-616`). That's intended and not "cross-overlay".
6. **Peer DNS queries** (TS acting as exit node / DNS for peers) come in as DNS-router exchanges with `Inbound=ts` (`endpoint.go:1042-1046`). The DNS-rule reject above blocks them.
7. **`reject` flood behaviour.** The default method switches to drop after 50 rejects in 30 s (`route/rule/rule_action.go:436-451`). Harmless for isolation; `method: drop` avoids the RST and log noise.
8. **Self-reply via the same endpoint** (hairpin `ts → ts`) is also rejected by the rule above. If it's ever wanted, add a narrower allow rule *before* it, for example `{"inbound":["ts"],"preferred_by":["ts"],"action":"route","outbound":"ts"}`. INFERRED.

---

## 5. `tailscale` DNS server type, and what `netbird` would mirror

### 5.1 Implementation (VERIFIED, `protocol/tailscale/dns_transport.go`)
It lives in **`protocol/tailscale/dns_transport.go`**, not `dns/transport/`.
* **Registration**: `dns.RegisterTransport[option.TailscaleDNSServerOptions](registry, C.DNSTypeTailscale, NewDNSTransport)` (`:43-45`). This is called from `include.registerTailscaleTransport` (`include/tailscale.go:28-30`) inside `include.DNSTransportRegistry()` (`include/registry.go:125-145`). Constant: `constant/dns.go:30`.
* **Options**: `{endpoint, accept_default_resolvers, accept_search_domain}` (`option/tailscale.go:73-77`).
* **Binding**: at Initialize, `endpointManager.Get(tag)`, type-assert `*Endpoint`, and claim the single `ep.onReconfigHook` slot. That allows **one DNS server per endpoint** (`:83-117`). `References()` returns the endpoint tag (`:119-121`).
* **`updateDNSServers(routerCfg, dnsCfg)`** on every reconfig (`:139-199`):
  * Route prefixes come from the router config's LocalAddrs, Routes, LocalRoutes and SubnetRoutes (`:273-292`).
  * Per-domain resolvers come from `dnsCfg.Routes`, and default resolvers from `dnsCfg.DefaultResolvers`. Each is built by `createResolver` as UDP, DoH or HTTP (`transport.NewUDPRaw`, `transport.NewHTTPSRaw`) with optional bootstrap (`:201-271`).
  * MagicDNS hosts come from `ExportLocalBackend().ExportMagicDNSHosts()` (`:181`).
  * All resolvers live in a per-update `adapter.Scope`, which is swapped atomically (`:145, 177-190`).
* **Exchange** (`:402-520`): hosts/MagicDNS answer directly, then the longest matching forwarded route, then NXDOMAIN for resolver-less local suffixes, then default resolvers if allowed. Search-domain expansion applies to single labels (`:432-461`).
* **Dialer** (`DNSDialer`, `:587-616`): if the server IP is in `routePrefixes`, use `endpoint.DialContext` / `ListenPacket`; otherwise use a direct `dialer.NewDefault`.
* **Interfaces**: `DNSTransportWithPreferredDomain` (`:310-316`) and `DNSTransportWithConfiguration` (`ServerAddresses`, `SearchDomains`) (`:298-308, 624-627`; `adapter/dns.go:73-82`). `Raw()` (`:294-296`) has no consumer outside libbox's own `LocalDNSTransport` (grep).

`adapter.DNSTransport` (`adapter/dns.go:61-71`):
```go
type DNSTransport interface {
    Lifecycle
    Type() string; Tag() string; Dependencies() []string
    Reset()
    Exchange(ctx context.Context, message *dns.Msg) (*dns.Msg, error)
    ExchangeAsync(ctx context.Context, message *dns.Msg, callback func(response *dns.Msg, err error))
}
```
Embed `dns.TransportAdapter` (`dns.NewTransportAdapter(type, tag, deps)`, `dns/transport_adapter.go:7-20`) for Type/Tag/Dependencies.

### 5.2 What a `netbird` DNS server needs (INFERRED)
* `option.NetBirdDNSServerOptions{Endpoint string; AcceptDefaultResolvers bool; AcceptSearchDomain bool}`, a `C.DNSTypeNetBird = "netbird"` constant, `RegisterDNSTransport` and a stub (§6).
* A reconfig hook on the netbird endpoint (the equivalent of `onReconfigHook`). It would fire when the NetBird netmap or DNS config changes, which means polling or subscribing to `embed.Client.GetLatestSyncResponse()` (NetBird side, not checked here). It feeds: custom zones (NetBird peer FQDNs → `hosts`), nameserver groups with domains (→ per-suffix resolvers), primary/default nameservers (→ default resolvers), search domains.
* A `DNSDialer` equivalent that sends resolver traffic to `nbEndpoint.DialContext` for overlay or routed IPs, and direct otherwise.
* `PreferredDomain` on both the transport (DNS `preferred_by`) and the endpoint (route `preferred_by`).
* **A closer template than Tailscale**: `protocol/openconnect/dns_transport.go` (397 LOC). It's a non-Tailscale VPN with pushed split DNS and the same endpoint-binding pattern (`:27-28, 55-80`), and it's documented as matching "split DNS and search domains pushed by the VPN server" (`docs/configuration/dns/rule.md:550`). `protocol/openconnect` is 1555 LOC in total.

---

## 6. Build tags, registration and the libbox build

### 6.1 Registration and stub pattern (VERIFIED)
* `include/tailscale.go` (`//go:build with_tailscale`) has thin forwarders: `registerTailscaleEndpoint`, `registerTailscaleTransport`, `registerTailcatInbound/Outbound`, `registerTailscaleCertificateProvider`, `registerDERPService` (`:1-38`).
* `include/tailscale_stub.go` (`//go:build !with_tailscale`) registers the same **option types** with constructors that return `E.New("Tailscale is not included in this build, rebuild with -tags with_tailscale")` (`:21-55`). Configs therefore still parse without the tag.
* `include/wireguard.go` and `include/wireguard_stub.go` follow the same pattern (`:10-12` / `:16-20`).
* The registries are built in `include/registry.go` (`EndpointRegistry :113-123`, `DNSTransportRegistry :125-145`, `ServiceRegistry :147-162`).
* A netbird integration needs: `include/netbird.go` (`with_netbird`), `include/netbird_stub.go` (`!with_netbird`), calls added to both registries, `C.TypeNetBird` in `constant/proxy.go` (and its `ProxyDisplayName` case, `:88-89, 118-119` for the existing ones), and `C.DNSTypeNetBird` in `constant/dns.go`. INFERRED.

### 6.2 Tags present in the tree (VERIFIED, grep of `//go:build`)
`with_tailscale` (40 files), `with_quic`, `with_usbip`, `with_acme`, `with_utls`, `with_naive_outbound`, `with_cloudflared`, `with_wireguard` (3), `with_ccm`, `with_ocm`, `with_v2ray_api`, `with_openvpn`, `with_openconnect`, `with_grpc`, `with_dhcp`, `with_clash_api`, `with_reality_server`, `with_ech`, `with_external_windivert`.
**`with_gvisor` doesn't appear in sing-box itself.** It gates only `sing-tun/stack_gvisor_*.go` (`stack_gvisor_lazy.go:1`, …). DOCS: `with_gvisor` is not default and is only needed for the deprecated `gvisor`/`mixed` TUN stacks (`docs/installation/build-from-source.md:62`; `docs/configuration/inbound/tun.md:558-578`). `with_low_memory` gates `sing/common/buf/buffer_low_memory.go:1`.

### 6.3 libbox Apple build (VERIFIED, `cmd/internal/build_libbox/main.go`)
* `sharedTags` (`:66, 69`): `with_quic, with_wireguard, with_utls, with_naive_outbound, with_clash_api, with_usbip, with_openvpn, with_openconnect, badlinkname, tfogo_checklinkname0, with_tailscale, ts_omit_logtail, ts_omit_ssh, ts_omit_drive, ts_omit_taildrop, ts_omit_webclient, ts_omit_doctor, ts_omit_capture, ts_omit_kube, ts_omit_aws, ts_omit_synology, ts_omit_bird`
* `darwinTags` (`:67`): `with_dhcp, grpcnotrace`. Apple tags are `sharedTags + darwinTags` (`:221`), plus `debug` when `-debug` is set (`:225-227`).
* Command (`:201-230`):
  ```
  gomobile bind -v -target ios,iossimulator,tvos,tvossimulator,macos -libname=box \
    -tags-not-macos=with_low_memory -iosversion=15.0 -macosversion=13.0 -tvosversion=17.0 \
    -trimpath -buildvcs=false \
    -ldflags "-X github.com/sagernet/sing-box/constant.Version=<tag> -X runtime.godebugDefault=multipathtcp=0,tlssha1=1 -checklinkname=0 -s -w -buildid=" \
    -tags <tags joined by ,> ./experimental/libbox
  ```
  Linker flags come from `cmd/internal/build_shared/flags.go:5-15`. With `-debug` the target is only `ios` (`:195-196`). The output `Libbox.xcframework` is moved to `../sing-box-for-apple/Libbox.xcframework` (`:240-247`). `-tags-not-macos` is a SagerNet gomobile extension (INFERRED), so iOS/tvOS get `with_low_memory`.
* Entry points: `make lib_apple` runs `go run ./cmd/internal/build_libbox -target apple` (`Makefile:258-259`). `make lib_install` installs `github.com/sagernet/gomobile/cmd/{gomobile,gobind}@v0.1.13` (`Makefile:261-263`). Note that `go.mod` pins `github.com/sagernet/gomobile v0.1.12` (`go.mod:38`), a minor mismatch.
* CI (`.github/workflows/build.yml:1240-1300`): Go **1.27.4**, `GOTOOLCHAIN=local`, `.github/patch_go_for_ios.sh` (patches GOROOT `internal/cpu` so ios/arm64 detects AES/SHA), then `-platform ios/arm64` etc.
* **Go version**: `go.mod` has `go 1.26.11` and **no `toolchain` line** (`go.mod:3`). CI builds with 1.27.4 (`build.yml:57`, `:1269`).

---

## 7. go.mod versions (VERIFIED, `go.mod`; dependents from `go mod graph`)
| Module | Version | Notes |
|---|---|---|
| **gVisor** | `github.com/sagernet/gvisor v0.0.0-20260727.0-sing-box-mod.1` (indirect, `:174`) | Module path is `github.com/sagernet/gvisor` (its own `.mod`). Required by sing-tun, sagernet/tailscale and sing-cloudflared. Compiled only with `with_gvisor`, which is **absent from libbox**. **`gvisor.dev/gvisor` doesn't appear anywhere in the graph.** |
| **wireguard-go** | `github.com/sagernet/wireguard-go v0.0.8-0.20261126003404-5825d8004736` (`:59`) | Module path is `github.com/sagernet/wireguard-go`. Required by sing-box and sagernet/tailscale. `golang.zx2c4.com/wireguard` (core) **isn't in the graph**. Only `golang.zx2c4.com/wireguard/wgctrl v0.0.0-20241231184526-a9ab2273dd10` (`:77`) and `golang.zx2c4.com/wireguard/windows v1.0.1` (indirect) are. |
| **tailscale** | `github.com/sagernet/tailscale v1.106.3-sing-box-1.15-mod.1` (`:58`) | Renamed fork (module path `github.com/sagernet/tailscale`), go 1.26.0. |
| sing-tun | `v0.9.7-0.20261206005929-95b95fdbf4fc` (`:57`) | |
| sing | `v0.9.7-0.20261206004715-de294b3b5cc2` (`:46`) | |
| golang.org/x/net | `v0.63.0` (`:72`) | |
| golang.org/x/crypto | `v0.59.0` (`:69`) | |
| golang.org/x/sys | `v0.50.0` (`:74`) | |
| pion | `github.com/pion/dtls/v3 v3.1.5`, `pion/logging v0.2.4`, `pion/transport/v4 v4.0.2` (all indirect, `:131-133`) | Pulled in by `sing-openconnect` only. **No `pion/ice`, `pion/stun`, `pion/transport/v3`.** |
| quic-go | `github.com/sagernet/quic-go v0.66.0-sing-box-mod.1.0.20261130042949-65dfae751cb1` (`:40`) | Fork with its own path. `github.com/quic-go/quic-go` **isn't in the graph**. Only `github.com/quic-go/qpack v0.6.0` (indirect, `:135`). |
| gRPC / protobuf | `google.golang.org/grpc v1.85.0`, `google.golang.org/protobuf v1.36.12` (`:79-80`) | NetBird uses both. MVS will raise one side. INFERRED. |
| gomobile | `github.com/sagernet/gomobile v0.1.12` (`:38`) | |
| **replace directives** | **none** (grep of `replace` / `=>` in `go.mod`) | |

INFERRED consequences for the NetBird diff:
* All SagerNet forks use renamed module paths. NetBird's `gvisor.dev/gvisor`, `golang.zx2c4.com/wireguard` and `pion/*` therefore **coexist** with them: no import-path collision, but two userspace WireGuard implementations, sing-tun's Go stack plus a full gVisor, and two QUIC stacks if NetBird pulls `quic-go`. That's a binary-size and memory cost in the 50 MiB NE.
* **`replace` directives in NetBird's go.mod don't apply when NetBird is a dependency** (Go modules rule). Any NetBird forks pinned by `replace` (for example its wireguard-go or ICE forks) must be copied into the sing-box fork's `go.mod`.

---

## 8. Option structs and parsing

### 8.1 Shapes (VERIFIED)
`option/tailscale.go:15-38`:
```go
type TailscaleEndpointOptions struct {
    DialerOptions
    StateDirectory string `json:"state_directory,omitempty"`
    AuthKey string `json:"auth_key,omitempty"`
    ControlURL string `json:"control_url,omitempty"`
    Ephemeral bool `json:"ephemeral,omitempty"`
    Hostname string `json:"hostname,omitempty"`
    AcceptRoutes bool `json:"accept_routes,omitempty"`
    ExitNode string `json:"exit_node,omitempty"`
    ExitNodeAllowLANAccess bool `json:"exit_node_allow_lan_access,omitempty"`
    AdvertiseRoutes []netip.Prefix `json:"advertise_routes,omitempty"`
    AdvertiseExitNode bool `json:"advertise_exit_node,omitempty"`
    AdvertiseTags LegacyListable[string] `json:"advertise_tags,omitempty"`
    ListenPort uint16 `json:"listen_port,omitempty"`
    RelayServerPort *uint16 `json:"relay_server_port,omitempty"`
    RelayServerStaticEndpoints []netip.AddrPort `json:"relay_server_static_endpoints,omitempty"`
    SystemInterface bool `json:"system_interface,omitempty"`
    SystemInterfaceName string `json:"system_interface_name,omitempty"`
    SystemInterfaceMTU uint32 `json:"system_interface_mtu,omitempty"`
    UDPTimeout UDPTimeoutCompat `json:"udp_timeout,omitempty"`
    SSHServer *TailscaleSSHServerOptions `json:"ssh_server,omitempty"`
    TaildropDirectory string `json:"taildrop_directory,omitempty"`
    OnDemand bool `json:"on_demand,omitempty"`
}
type TailscaleDNSServerOptions struct { Endpoint string `json:"endpoint,omitempty"`; AcceptDefaultResolvers bool `json:"accept_default_resolvers,omitempty"`; AcceptSearchDomain bool `json:"accept_search_domain,omitempty"` } // :73-77
```
`option/wireguard.go:9-34`: `WireGuardEndpointOptions{System, Name, MTU, Address badoption.Listable[netip.Prefix], PrivateKey, ListenPort, Peers []WireGuardPeer, UDPTimeout badoption.Duration, UDPMapping/UDPFiltering UDPNATBehavior, UDPNATMax, Workers, OnDemand, DialerOptions}` and `WireGuardPeer{Address, Port, PublicKey, PreSharedKey, AllowedIPs LegacyListable[netip.Prefix], PersistentKeepaliveInterval, Reserved []uint8}`.
`option.DialerOptions{Detour; AbstractDialerOptions{BindInterface, Inet4/6BindAddress, RoutingMark, NetNs, ConnectTimeout, TCP*, UDPFragment, DomainResolver, NetworkStrategy, NetworkType, FallbackNetworkType, FallbackDelay, …}}` (`option/outbound.go:80-110`).

### 8.2 Parsing (VERIFIED)
* `option.Endpoint{Type, Tag, Options any}`. `UnmarshalJSONContext` reads `type` and `tag`, gets `EndpointOptionsRegistry` from ctx, calls `CreateOptions(type)` (which returns `new(Options)` registered via `endpoint.Register`), then unmarshals the remaining fields into it with `badjson.UnmarshallExcludedContext`. Unknown fields are rejected by the strict decoder (`option/endpoint.go:18-49`; registry at `adapter/endpoint/registry.go:55-63`).
* Schema: `DescribeSchema` uses `registryUnion` over the registry (`option/endpoint.go:51-58`).
* DNS servers parse the same way: `DNSServerOptions.UnmarshalJSONContext` uses `DNSTransportOptionsRegistry.CreateOptions(type)` (`option/dns.go:104-135`).
* `options.Endpoints []Endpoint` is at `option/options.go:25`.

INFERRED shape for `option/netbird.go`: `NetBirdEndpointOptions{DialerOptions (note: embed can't honour Detour/BindInterface, so reject them at construction), ManagementURL, SetupKey, StateDirectory, Hostname/DeviceName, MTU, BlockInbound (default true), DisableClientRoutes, DisableIPv6, LazyConnection, WireguardPort, OnDemand}` and `NetBirdDNSServerOptions{Endpoint, AcceptDefaultResolvers, AcceptSearchDomain}`.

---

## 9. Platform interface, memory and socket-loop avoidance on Apple

### 9.1 What endpoints use from the platform (VERIFIED)
`adapter.PlatformInterface` (`adapter/platform.go:12-63`). The relevant methods are `UsePlatformAutoDetectInterfaceControl`, `AutoDetectInterfaceControl(fd)`, `UsePlatformNetworkInterfaces`, `UnderNetworkExtension`, `NetworkExtensionIncludeAllNetworks`, `UsePlatformNotification` / `SendNotification`, `TailscaleHostname`, `UsePlatformDefaultInterfaceMonitor`.
* TS uses: `TailscaleHostname` (`endpoint.go:140`), `SendNotification` for the auth URL (`:435-447`), `UsePlatformNetworkInterfaces` / `UsePlatformAutoDetectInterfaceControl` / `AutoDetectInterfaceControl` in the system binding (`system_binding.go:35-94`), and `UnderNetworkExtension` in tailssh (`tailssh/session_unix.go:21`).
* libbox wrapper on Apple: `UsePlatformNetworkInterfaces() = true`, `UsePlatformDefaultInterfaceMonitor() = true`, `UsePlatformInterface() = true`, and the rest delegate to Swift (`experimental/libbox/service.go:45-55, 107-120, 160-166, 275-277`). Swift returns `underNetworkExtension() = true` and `includeAllNetworks() = overridePreferences?.includeAllNetworks ?? false` (false on tvOS) (`apple/Library/Network/ExtensionPlatformInterface.swift:434-444`). For auto-detect control, Swift implements `usePlatformAutoDetectControl() -> false` and `autoDetectControl(_:)` as a no-op (`:253-257`). Those names don't match the Go method `UsePlatformAutoDetectInterfaceControl` (`experimental/libbox/platform.go:7-8`); see Open questions.

### 9.2 How outbound sockets avoid the TUN on Apple (VERIFIED + INFERRED)
* **sing-box default dialer** (`common/dialer/default.go:114-141`). When `route.auto_detect_interface` is set and the platform uses platform network interfaces (Apple, Android), it appends `networkManager.ProtectFunc()`. On Apple that's **nil**, because `UsePlatformAutoDetectInterfaceControl` is false (`route/network.go:389-398`). Interface choice then comes from `network_strategy` (default `NetworkStrategyDefault`). Off-platform it uses `AutoDetectInterfaceFunc` (IP_BOUND_IF to the default interface) (`route/network.go:361-387`).
* **Tailscale's own sockets** (`system_binding.go:78-93`). On the platform path with no auto-detect control, the binding installs an **empty** `ControlFunc`, with this comment: *"NEPacketTunnelProvider sockets are excluded from tunnel routes by NECP; the empty override only suppresses tailscale's own default-interface bind, which would select the sing-box utun."* So on iOS **no explicit bind is used. The loop is avoided by NECP**, which excludes sockets opened by the NE process from the tunnel routes. VERIFIED (code comment); the NECP behaviour itself is DOCS/INFERRED (Apple).
* **Consequence for NetBird `embed`** (INFERRED). Its raw `net.Dial` / `net.ListenUDP` sockets for management, signal, relay, STUN and WireGuard UDP are created in the same NE process, so NECP excludes them too and they don't loop into sing-box's utun. That holds without a custom dialer. Two remaining risks:
  1. NetBird code that **binds to an interface it picks itself** (like Tailscale's default-interface bind, which "would select the sing-box utun"). Watch for interface enumeration in ICE host-candidate gathering, which could advertise the utun address or bind to it.
  2. `includeAllNetworks = true`. sing-tun refuses the `system`/`mixed` stacks under it (`sing-tun/stack.go:72-78`). Whether NE-process sockets are still exempt under includeAllNetworks needs testing on a device.
  Also: NetBird's control-plane DNS (Go resolver / getaddrinfo) bypasses sing-box DNS rules, unlike TS's `LookupHook` (`endpoint.go:209-211`).
* **Interface changes.** `NetworkManager.ResetNetwork` fans out `InterfaceUpdated` (`route/network.go:501-511`). TS injects a netmon event (`endpoint.go:619-627`) and also watches the interface finder to `netMon.Poll()` (`system_binding.go:131-149`). WG rebinds (`wireguard/endpoint.go:175-200`). A netbird endpoint should forward this to whatever NetBird exposes for network change, if anything.

### 9.3 Memory / OOM killer (VERIFIED)
* `oomkiller.DefaultAppleNetworkExtensionMemoryLimit = 50 MiB`, GC percent 50 (`service/oomkiller/policy.go:13-16`). On iOS under the NE the policy is forced to `network_extension` with a 50 MiB limit (`:44-48`).
* `libbox.ReloadSetupOptions`: when the OOM killer is enabled on iOS and no limit is given, it sets `debug.SetGCPercent(50)` and `debug.SetMemoryLimit(RuntimeMemoryLimit(50MiB))` (the armed threshold below the limit). Otherwise `SetMemoryLimit(MaxInt64)` (`experimental/libbox/setup.go:90-113`; `service/oomkiller/timer.go:411-413`). **`GOMEMLIMIT` itself isn't read. sing-box calls `debug.SetMemoryLimit` explicitly.**
* The daemon auto-injects an `oom-killer` service when enabled (`daemon/instance.go:106-119`). It monitors Darwin memory pressure via a dispatch source (`service/oomkiller/service_darwin.go:10-87`). On trigger it flushes the cache file, sets pressure to Critical, runs `badCleanup()` and calls `FreeOSMemory` (`service/oomkiller/timer.go:356-366`).
* Endpoints consume it through `oomkiller.MemoryPressure(ctx) func() tun.MemoryPressure` (`service/oomkiller/service.go:52-62`). TS passes it to its netstack (`endpoint.go:256`), WG to `Initialize` (`wireguard/endpoint.go:148`), and TUN to its stack (`protocol/tun/inbound.go:501-505`).
* **NetBird's internal gVisor stack can't take this signal** (INFERRED). The best a netbird endpoint can do is lower its buffers through `embed` options (MTU, performance) and close idle state on `SetKeepIdleConnections(false)`.

---

## Implications for a netbird endpoint

1. **The interface surface is small.** Embed `endpoint.Adapter` with `Network: [tcp, udp]` (no `icmp`, because the router would only fall through to a fake echo). Implement `Start` (Initialize: mkdir state and build `embed.Options`; PostStart: `client.Start` asynchronously plus `scope.Add(client.Stop)`), `DialContext` (domains through `dnsRouter.Lookup`, then `N.DialSerial`, as TS does at `endpoint.go:780-786`), `ListenPacket` and `ListenPacketWithDestination` (wrap `client.ListenUDP`), `PreferredAddress` / `PreferredDomain`, `InterfaceUpdated`, and optionally `OnDemand`. Don't implement `FlowOutbound` / `tun.Port`: `embed` has no packet I/O.
2. **ICMP to NetBird peers will lie** (local echo reply) unless a `network: icmp` + NetBird-prefix `reject` rule is shipped in the template config. Document it.
3. **Isolation** comes from `inbound` reject rules at index 0 of both route and DNS rules. A netbird endpoint is outbound-only by construction (no handler feeding `router.RouteConnectionEx`), so the main risks are on the TS and WG ingress side. The host-flow bypass (§4.3 pitfall 3) only reaches the iOS host.
4. **Preferred routes and DNS** need NetBird netmap data: peer IPs, routed prefixes, DNS zones and nameserver groups from `GetLatestSyncResponse()`, refreshed on change. Use them for `PreferredAddress` (peers ∪ routes), `PreferredDomain`, and a new `netbird` DNS server modelled on `protocol/openconnect/dns_transport.go` (preferred over the Tailscale one, which depends on fork-only hooks such as `SetOnReconfigListener` and `ExportMagicDNSHosts`).
5. **Socket loops** are prevented by NECP for NE-process sockets. sing-box relies on this on Apple (`system_binding.go:87-93`). No custom dialer is needed, but `detour`, `bind_interface` and similar `DialerOptions` can't be honoured. Reject them in the constructor instead of silently ignoring them.
6. **Memory**: libbox currently links **no gVisor**. NetBird `embed` adds gvisor.dev/gvisor, a second wireguard-go, pion/ice and gRPC clients inside a 50 MiB jetsam budget, with GC tuned to 50% and a soft limit. That's probably the biggest feasibility risk; measure early with a macOS CLI build plus `debug` tags.
7. **Build**: add `with_netbird` to `sharedTags` / `darwinTags` in `cmd/internal/build_libbox/main.go:66-69`, create the include and stub pair, and copy NetBird's `replace` directives into the sing-box fork's `go.mod`. Go 1.26.11 minimum (go.mod), 1.27.4 in CI.
8. **UI / login**: status, the SSO login URL and reauth need new `adapter.NetBirdEndpoint` methods, daemon gRPC RPCs, protobuf messages and `CommandClient` wrappers, mirroring `adapter/tailscale.go`, `daemon/started_service.go:1573-1783` and `experimental/libbox/command_client.go:1125`. The existing RPCs check `Type() == "tailscale"`. The platform notification path (`SendNotification` with `OpenURL`) can be reused directly for "waiting for authentication".

## Open questions

1. **Swift/Go method name mismatch.** Swift implements `usePlatformAutoDetectControl` / `autoDetectControl` (`apple/Library/Network/ExtensionPlatformInterface.swift:253-257`), but the Go interface declares `UsePlatformAutoDetectInterfaceControl` / `AutoDetectInterfaceControl` (`experimental/libbox/platform.go:7-8`). Either the SagerNet gomobile fork renames it, or the checked-out app is aligned with a different libbox. It returns false in either case, so §9.2 holds. Confirm by building or by reading the generated `Libbox.h`. No xcframework is checked into the app repo.
2. **NECP and `includeAllNetworks`.** Are NE-process sockets (NetBird's raw sockets) still exempt from the tunnel when includeAllNetworks is on? This needs an on-device test.
3. **NetBird ICE interface enumeration on iOS.** Does it pick up or bind to the sing-box utun? Needs testing, or an `embed` / ICE option to filter interfaces (NetBird side).
4. **Change notification.** Does `embed` offer a callback for netmap or DNS changes, or must the endpoint poll `GetLatestSyncResponse()`? This decides the reconfig hook design (NetBird side).
5. **Possible upstream quirk.** `collectDNSRulePreferredBy` appends DNS-server tags to the *outbound* reference queue (`route/reference_rule.go:116-122, 170`). They resolve to nothing there, so DNS servers referenced only through DNS-rule `preferred_by` may not be marked referenced for on-demand bookkeeping. INFERRED; it affects `on_demand` only.
6. **`with_gvisor` interaction.** If NetBird pulls `gvisor.dev/gvisor` and someone also builds with `with_gvisor`, two gVisor copies would be linked (`github.com/sagernet/gvisor` and `gvisor.dev/gvisor`). They're distinct paths, so this is legal Go, but the size cost is large. Keep `with_gvisor` off.
7. ~~Start timeout~~ Resolved, VERIFIED: `taskmonitor` only logs `"... take too much time to finish!"` and never aborts (`common/taskmonitor/monitor.go:23-27`). A blocking `client.Start` in PostStart would therefore stall the whole box start, including the later `StartStateStarted` stage and the NE start completion, until NetBird connects or fails. That is a reason to run it asynchronously (INFERRED).
