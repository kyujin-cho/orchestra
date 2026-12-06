# 02 — NetBird client internals relevant to a sing-box `netbird` endpoint

Source tree: `NetBird checkout` at `origin/main` **c6e0765ad** (2026-12-05). Latest stable tag **v0.84.1**.
All paths below are relative to that tree unless prefixed. Tags:

- **VERIFIED**: read in code, with a `file:line` citation.
- **DOCS**: taken from external docs or another repo, with a URL.
- **INFERRED**: my reasoning from verified facts. Check these before relying on them.

**Differences between v0.84.1 and main** (`git diff --stat v0.84.1 origin/main`). None of them change what this document relies on:
- `client/embed/embed.go` differs by one comment-style line.
- `go.mod` bumps: grpc 1.80.0 to 1.85.0, x/net 0.58 to 0.60, x/crypto 0.55 to 0.57, x/sys 0.47 to 0.48, coder/websocket 1.8.14 to 1.8.15, and otel.
- `go.mod` on v0.84.1 still has `pion/turn/v3`, `pion/stun/v2`, `pion/transport/v2` and `pion/dtls/v2` as deps. Main dropped them and made `pion/turn/v4` direct.
- New `ForceRelay` config (`client/internal/connect.go:734` on main).
- iOS route notifier batching (`client/internal/routemanager/notifier/notifier_ios.go:41-58` on main).
- DNS upstream demotion logic (`client/internal/dns/upstream.go`).

**Important:** the iOS netstack blocker in §2.4 exists identically in both versions. `client/iface/iface_new_ios.go` and the `engine.go` iOS switches are unchanged.

---

## 1. `client/embed`: public API and what it does internally

### 1.1 Public surface (VERIFIED)

**Errors** (`client/embed/embed.go:31-36`):
- `ErrClientAlreadyStarted`
- `ErrClientNotStarted`
- `ErrEngineNotStarted`
- `ErrConfigNotInitialized`

**Aliases:**
- `PeerStatusConnected` (`embed.go:40`)
- `PeerConnStatus = peer.ConnStatus` (`embed.go:44`)
- Expose types (`client/embed/expose.go:10-27`)
- Capture types (`client/embed/capture.go`)

**`Options`** (`embed.go:62-125`):

| Field | Semantics / default | Where applied |
|---|---|---|
| `DeviceName` | Peer hostname reported to management. Put into ctx as `system.DeviceNameCtxKey` (`embed.go:298`). If empty, falls back to `os.Hostname()` on darwin (`client/system/info_darwin.go:68-69`). On iOS it falls back to the literal `"hostname"` (`client/system/info_ios.go:40`). | Start |
| `SetupKey` / `JWTToken` / `PrivateKey` | Exactly one is required (`embed.go:146-166`). `PrivateKey` overrides the config's WG key and regenerates the in-memory `AuthKey` (`embed.go:244-251`). | New / Start |
| `ManagementURL` | Default `https://api.netbird.io:443` (`client/internal/profilemanager/config.go:40`, `:570-571`). | New |
| `PreSharedKey` | WG PSK. | New |
| `LogOutput`, `LogLevel` | Change the **process-global** logrus (`embed.go:180-190`). | New |
| `NoUserspace` | When false (the default), New sets **process-global env** `NB_USE_NETSTACK_MODE=true` and `NB_NETSTACK_SKIP_PROXY=true` (`embed.go:192-199`). | New |
| `ConfigPath` | Empty means an in-memory config (`embed.go:231-235`). | New |
| `StatePath` | Sets env `NB_DNS_STATE_FILE` (`embed.go:201-205`). Empty in netstack mode means in-memory state (`embed.go:277`, `client/internal/connect.go:305-307`). | New / Run |
| `DisableClientRoutes` | See §3.4. | config |
| `DisableIPv6`, `BlockInbound`, `BlockLANAccess`, `EnableRosenpass`, `RosenpassPermissive` | Passed through to ConfigInput (`embed.go:215-230`). | config |
| — | **`DisableServerRoutes` is forced to `true`** (`embed.go:219`). The embedded peer never acts as a routing peer. | config |
| `LazyConnectionEnabled *bool` | nil follows the management flag. A set value forces `"on"`/`"off"` (`embed.go:253-260`). | New |
| `WireguardPort *int` | nil keeps the config value. The default port is 51820 (`client/iface/iface.go:30`, `profilemanager/config.go:358`). 0 means random. `freePort` also falls back to a random port when 51820 is busy (`connect.go:864-885`). | config |
| `MTU *uint16` | Validated against 576..8192 (`embed.go:174-178`). The final MTU is the local value, else the management `PeerConfig.mtu`, else 1280 (`connect.go:791-803`, `client/iface/iface.go:27`). | New / Run |
| `DNSLabels` | Extra DNS labels for this peer (`embed.go:207-211`). | config |
| `NATExternalIPs` | ICE external IP map. | config |
| `Performance{PreallocatedBuffersPerPool, MaxBatchSize}` | **Process-global** wireguard-go knobs (`embed.go:127-143`, `:262-267`). | New |

`New` also calls `config.ApplyMDMPolicy(mdm.NewLoader(nil).Load())` (`embed.go:242`). On iOS and Android, a nil fetcher means no MDM policy (`client/mdm/policy_mobile.go`).

**`Client` methods:**
- `Start(ctx)` (`embed.go:283`)
- `Stop(ctx)` (`:351`)
- `GetConfig()` (`:384`)
- `Dial` / `DialContext` (`:395`, `:410`)
- `ListenTCP(addr)` (`:416`)
- `ListenUDP(addr)` (`:437`)
- `NewHTTPClient()` (`:459`)
- `Expose(ctx, req)` (`:471`)
- `IdentityForIP(ip)` (`:499`)
- `Status()` (`:511`)
- `GetLatestSyncResponse()` (`:527`)
- `SetLogLevel` (`:542`)
- `VerifySSHHostKey` (`:564`)
- `SetPerformance` (`:579`)
- `StartCapture` / `StopCapture` (`:595`, `:630`)

**Not exposed by embed:**
- The status recorder: the `recorder` field is unexported (`embed.go:55`).
- Route selection / exit-node choice.
- `ExtendAuthSession`.
- Network-change notifications.
- The engine's `RunHealthProbes` without side effects.

### 1.2 What `Start` does (VERIFIED)

1. Builds a ctx from `context.Background()` (not from the caller's ctx) and stores DeviceName in it (`embed.go:290-298`). OS name and version context keys are **not** set (see §8).
2. `auth.NewAuth(...)` (`embed.go:300`) dials management.
   - `mgm.NewClient`, then `nbgrpc.CreateConnection`, using `grpc.WithBlock`, a 30 s dial timeout, and keepalive 30 s/10 s (`client/grpc/dialer.go:31-65`).
   - The dial is wrapped in `backoff.Retry` with `MaxElapsedTime = 10s` (`client/grpc/dialer.go:22-27`, `shared/management/client/grpc.go:158-171`).
   - **If management is unreachable, Start fails with "create auth client" after roughly 10-40 s.** It does not retry forever.
3. `authClient.Login(ctx, setupKey, jwt)` (`embed.go:306`) runs with its own backoff: 0.5 s to 10 s, **MaxElapsedTime 2 min** (`client/internal/auth/auth.go:435-488`).
   - InvalidArgument and PermissionDenied errors are permanent (`auth.go:476-479`, `:492-501`).
   - Login first tries a plain Login. On PermissionDenied ("registration needed") it calls `Register(setupKey, jwt)` (`auth.go:216-238`).
   - A setup key used on an expired SSO peer is rewritten to `errSetupKeyOnSSOExpiredPeer` (`auth.go:228-230`, `:30-40`).
4. `internal.NewConnectClient(ctx, config, recorder, [WithInMemoryState])` and `SetSyncResponsePersistence(true)` (`embed.go:309-314`).
   - **embed does not pass `WithNetEvents`**, so `netMgr` is nil. The "no network" gating is a no-op (`client/netevents/netevents.go:99-104`).
5. `go client.Run(run, "")`. Start then blocks until one of three things happens (`embed.go:318-341`):
   - `run` is closed, meaning success.
   - A startup error arrives.
   - `startCtx` is done, which triggers cancel and `client.Stop()`.

**What "started" means:** `run` is closed in `connect.go:531-537`. That happens only after all of these:
- management Login (`connect.go:402`)
- Signal connect (`:442`)
- relay manager Serve (`:495`)
- `engine.Start` (`:519`)

**It does not wait for any peer to connect.** VERIFIED.

**Run loop (`ConnectClient.run`, `connect.go:212-588`):**
- `backoff.ExponentialBackOff{1 s initial, ×1.7, max 15 s, MaxElapsed 3 months}` (`connect.go:265-273`), wrapped with `c.ctx` (`:568`).
- Each iteration does: management client, Login, Signal, relay, `NewEngine`, `engine.Start`, then blocks on `<-engineCtx.Done()` (`:539`), then `engine.Stop()` and `backOff.Reset()`.
- If the management Sync stream fails permanently, the engine sets `ErrResetConnection` and cancels (`client/internal/engine.go:1580-1586`). The loop then rebuilds everything.

**Login-required or expired after Start (VERIFIED + INFERRED):**
- If `loginToManagement` returns `PermissionDenied`, the loop sets `StatusNeedsLogin`, calls `c.runCancel()`, and returns `backoff.Permanent` (`connect.go:406-410`, `:581-584`).
- In embed that error is written to the buffered `clientErr` channel that nobody reads after Start (`embed.go:319-324`). **embed gives no notification.**
- `c.connect` stays non-nil. `getEngine()` returns `ErrEngineNotStarted` because `c.engine` was set back to nil (`connect.go:541-543`, `embed.go:650-653`). `Status().ManagementState.Connected` becomes false.
- The only way to recover is `Stop` followed by a new `New`/`Start` with a fresh JWT or setup key.

**Goroutines and listeners started by `engine.Start`** (`client/internal/engine.go:574-768`):

- WG interface: netstack device plus wireguard-go device plus ICE bind UDP socket on WgPort (`:599-607`, `:670-680`).
- Rosenpass manager, only if enabled (`:614-630`).
- DNS server with an in-memory filter hook (`:637-645`, `:702-704`).
- Route manager (`:647-667`).
- Userspace firewall (uspfilter) (`:676`).
- NAT port-mapper (UPnP/NAT-PMP/PCP) goroutine on WgPort (`:696-699`). It can be disabled with `NB_DISABLE_NAT_MAPPER` (`client/internal/portforward/env.go:11`, `manager.go:72-76`).
- Certificate-posture watcher (`:702-705`).
- Connection manager (`:730`).
- Signal/relay watcher (`:742-743`).
- Signal receive (`:745`).
- Management Sync stream (`:748`, `:1572-1590`).
- Management Job stream (`:749`).
- Network monitor. It is **skipped in netstack mode** (`engine.go:2519-2523`) and is a stub on iOS (`client/internal/networkmonitor/monitor_mobile.go`).
- WG interface monitor (`:759-767`).
- Session-expiry watcher (`client/internal/auth/sessionwatch/watcher.go`).

Other outbound connections:
- Metrics push, if `NB_METRICS_PUSH_ENABLED` is set or management enables it (`connect.go:248-262`, `:416-418`; `client/internal/metrics/metrics.go:267-292`).
- Flow logging gRPC, if management enables it.

**Socket proxies:** with `NB_NETSTACK_SKIP_PROXY=true` (which embed sets), **no SOCKS5 listener** is started (`client/iface/netstack/tun.go:44-53`). Without it, a SOCKS5 proxy would listen on `127.0.0.1:<DefaultSocks5Port>`.

`Stop(ctx)` cancels and calls `connect.Stop()` with a deadline (`embed.go:351-381`).

**Status() cost:** every call to `Status()` runs `engine.RunHealthProbes(ctx, false)` (`embed.go:516-521`). That probe:
- checks Signal and management health, which is an RPC with a 5 s timeout (`shared/management/client/grpc.go:36`, `:573`),
- refreshes WG stats,
- probes STUN/TURN (`engine.go:2451-2491`).

Polling `Status()` frequently therefore costs network traffic.

---

## 2. Netstack (userspace) mode

### 2.1 Device construction (VERIFIED)

`iface.NewWGIFace` chooses `device.NewNetstackDevice` when `netstack.IsEnabled()`. This applies on all non-linux, non-ios, non-android, non-js builds (`client/iface/iface_new.go:1-27`), on Linux, and on Android (`client/iface/iface_new_android.go:14-21`).

`TunNetstackDevice.create()` (`client/iface/device/device_netstack.go:56-96`):
- DNS address = **last usable IP of the overlay network** via `nbnet.GetLastIPFromNetwork(network, 1)` (`:60`). For example, `100.x.255.254` on a /16.
- `NewNetStackTun(listenAddr, [v4, v6?], dnsAddr, mtu).Create()` calls `wgbackend.CreateNetTUN` (`client/iface/netstack/tun.go:34-41`), which is `github.com/netbirdio/wireguard-go/tun/netstack.CreateNetTUN` (`client/iface/wgbackend/tun.go:19`).
- The TUN is wrapped in `FilteredDevice` (the uspfilter hook point, `:76`) and handed to `wgbackend.NewDevice` with the ICE bind (`:79-83`).

The gVisor stack (`$GOMODCACHE/github.com/netbirdio/wireguard-go@v0.0.0-20261021152105-0de46b309cdb/tun/netstack/tun.go`):
- Module **`gvisor.dev/gvisor`**, the upstream path, not sagernet's fork. Resolved version **`v0.0.0-20260219192049-0f2374377e89`** (netbird `go.mod:153`). The wireguard-go fork itself requires `v0.0.0-20250503011706-39ed1f5ac29c` (its `go.mod`).
- Protocols: ipv4, ipv6, tcp, udp, **icmp4, icmp6**, with `HandleLocal: true` (`tun.go:58-62`).
- `channel.New(1024, mtu, "")` (`:65`), SACK on (`:72-76`), a single NIC 1, local addresses added, default v4/v6 routes to NIC 1 (`:87-117`).
- No promiscuous or spoofing mode. Only connections that terminate at the overlay IPs are possible.

### 2.2 How `Dial` / `ListenTCP` / `ListenUDP` map (VERIFIED)

- `Client.Dial(ctx, network, addr)` calls `engine.GetNet()` and then `NetstackNet.DialContext` (`embed.go:395-407`, `engine.go:2760-2773`).
  - Accepted networks: `^(tcp|udp|ping)(4|6)?$` (`tun.go:974`).
  - Hostnames are resolved by the netstack's own resolver against the NetBird DNS IP (`tun.go:976-1003`, `:832`). An IP literal skips DNS.
  - `tcp` maps to `DialContextTCPAddrPort` (gonet.TCPConn). `udp` maps to `DialUDPAddrPort` (a connected gonet.UDPConn). `ping` maps to `DialPingAddr` (`tun.go:1043-1050`).
- `ListenTCP(":port")` / `ListenUDP(":port")` **ignore the host part and bind to the engine's IPv4 overlay address only** (`embed.go:416-455`, `engine.go:2775-2784`). There is no IPv6 listen through embed.
- `NewHTTPClient()` is an `http.Transport` with `DialContext: c.Dial` (`embed.go:459-467`).

### 2.3 MTU and ICMP

**MTU (VERIFIED):** the same MTU is used for the gVisor channel endpoint, the netstack TUN and the WG device (`device_netstack.go:70`, `tun.go:65`). It is chosen by `selectMTU` (§1.1). It also sets the global DNS MTU (`connect.go:800`).

**ICMP (VERIFIED):** possible. `Dial(ctx, "ping4"|"ping6", ip)` returns a `*netstack.PingConn` backed by a gVisor ICMP endpoint (`tun.go:334-383`):
- `Write` sends an ICMP echo message (the caller supplies the ICMP header and body).
- `ReadFrom` returns replies (`tun.go:426-480`).
- `ListenPing` exists on `NetstackNet` but is not wrapped by embed.

**`NoUserspace=true` (VERIFIED):** the netstack env vars are not set (`embed.go:192`). The kernel or userspace TUN path is used instead (needs root), along with a real OS DNS host manager and routes. `Dial`, `Listen*` and `NewHTTPClient` then fail with "failed to get netstack" because `GetNet()` returns nil (`engine.go:2768-2771`; for example `client/iface/device/device_ios.go:164-166`).

### 2.4 BLOCKER: embed netstack mode does not work under `GOOS=ios` (VERIFIED)

sing-box's iOS/tvOS libbox is built with gomobile, which means `GOOS=ios`. Under that build tag:

1. **`client/iface/iface_new_ios.go:12-21`** always constructs `device.NewTunDevice(..., opts.MobileArgs.TunFd)` and ignores `netstack.IsEnabled()`.
2. `engine.newWgIface` sets `MobileArgs.TunFd = mobileDep.FileDescriptor`, which is 0 for embed (`engine.go:2283-2286`). `TunDevice.Create` then fails with `ErrInvalidTunnelFD` (`client/iface/device/device_ios.go:44-64`).
3. Before that, `wgInterfaceCreate` calls `e.mobileDep.NetworkChangeListener.SetInterfaceIP(...)` (`engine.go:2296-2297`). For embed this is a **nil interface method call**, which panics. `MobileDependency{}` is the zero value (`connect.go:159`, `client/internal/mobile_dependency.go:13-31`).
4. `newDnsServer` takes the iOS branch, `NewDefaultServerIos(..., e.mobileDep.DnsManager /*nil*/ ...)` (`engine.go:2328-2330`).
5. The iOS upstream resolver binds private upstreams to the utun via `IP_BOUND_IF` on `iface.Name()` (`client/internal/dns/upstream_ios.go:44-118`). In netstack mode no such interface exists.
6. In `connect.go:308-317`, a non-empty `StatePath` on iOS uses `mobileDependency.StateFilePath`, which is empty for embed. **Never pass `StatePath` on iOS.** The `inMemoryState` branch at `:305` wins only when StatePath is empty.

**Conclusion:** Design 1 (wrap embed) **requires a small NetBird fork/patch on iOS** even for pure netstack use. Minimum patch set (INFERRED):
- (a) `iface_new_ios.go`: honour `netstack.IsEnabled()` like `iface_new.go:17-18`.
- (b) `engine.go:2296`: nil-guard the listener.
- (c) `engine.go:2328`: use `NewDefaultServer` (or a nil-safe iOS server) when netstack is on.
- (d) `upstream_ios.go`: use `ExchangeWithNetstack` when `wgIface.GetNet() != nil`. The interceptor already does the equivalent in `routemanager/dnsinterceptor/handler.go:576-592`.

On macOS (`GOOS=darwin`) embed netstack works as designed.

### 2.5 Hooks for injecting a TUN or packet I/O (affects Design 2)

| Hook | Where | Usable for TUN injection? |
|---|---|---|
| `device.TunAdapter` interface `{ConfigureInterface(addr, addrV6, mtu, dns, searchDomains, routes) (fd int, error); UpdateAddr; ProtectSocket(fd) bool}` | `client/iface/device/adapter.go:4-8`, Android only (`iface_new_android.go:25`, `engine.go:2278-2282`) | No. It returns an OS **fd**. Android only. |
| `MobileIFaceArguments{TunAdapter, TunFd}` | `client/iface/device/args.go:3-6` | iOS takes a utun **fd** only. `CreateTUNFromFile` on darwin calls `getsockopt(UTUN_OPT_IFNAME)` and `net.InterfaceByName` and opens an `AF_ROUTE` socket (`wireguard-go .../tun/tun_darwin.go:135-177`), so a socketpair cannot fake it. |
| `ConnectClient.RunOniOS(fd, NetworkChangeListener, IosDnsManager, statePath, cacheDir, logPath)` | `connect.go:188-210` | fd only. |
| `ConnectClient.RunOnAndroid(TunAdapter, ExternalIFaceDiscover, NetworkChangeListener, dnsAddrs, DnsReadyListener, ...)` | `connect.go:163-186` | fd only. |
| `iface.WGTunDevice` interface `{Create, Up, UpdateAddr, WgAddress, MTU, DeviceName, Close, FilteredDevice, Device, GetNet, GetICEBind}` | `client/iface/iface_new_js.go:12-24` (build `!android`), `client/iface/device_android.go:10-23` | **This is the natural seam,** but `WGIface.tun` is unexported and set only by `NewWGIFace` (`iface_new*.go`). There is no public setter. |
| `wgbackend.TUN = tun.Device` (wireguard-go) plus `newDeviceFilter(tun)` | `client/iface/wgbackend/tun.go:10`, `device_netstack.go:76`, `device_ios.go:87` | A fork could add `device.NewInjectedDevice(tun.Device)` that mirrors `TunNetstackDevice` minus `CreateNetTUN`. That is about one new file plus a branch in `iface_new*.go` (INFERRED). |
| `wgbackend.ControlFns` (wireguard-go `conn.ControlFns`, an **exported mutable global slice**) | `client/iface/wgbackend/conn.go:20`; appended at `client/iface/bind/control.go:9-14`; used by `NewStdNetBind` in `ICEBind` (`client/iface/bind/ice_bind.go:77-93`) | Socket-option hook for WG/ICE UDP sockets only, not for the TUN. |
| `StartCapture` | `embed.go:595-627` | Pcap tap only. Read-only. |

**Verdict:** no existing public hook lets a caller supply a `tun.Device` or read/write packets. Design 2 needs a fork:
- a new device type wrapping a caller-provided `tun.Device` (sing-box's gVisor endpoint adapter),
- a constructor path,
- the same iOS nil-guards as §2.4 (INFERRED).

The interior already speaks wireguard-go's `tun.Device` (batch `Read(bufs, sizes, offset)` / `Write(bufs, offset)`), so the adapter surface is small.

---

## 3. Netmap / sync

### 3.1 `GetLatestSyncResponse` (VERIFIED)

- It returns `engine.syncStore.Get()` (`engine.go:2595-2607`). The store is filled by `persistSyncResponse(update)` on **every SyncResponse that carries a network map** (`engine.go:1100-1120`, `:1193-1207`). Config-only updates (nm == nil) return earlier and are not stored (`engine.go:1094-1102`).
- On iOS the store is **disk-backed** in `StateDir`, "to keep it out of the constrained process memory" (`client/internal/syncstore/factory_ios.go:5-9`). If there is no state path, StateDir is empty and falls back to `os.TempDir()` (`connect.go:474-478`).
- **Trap:** the client advertises `SyncMessageVersion = HighestSyncMessageVersion = ComponentNetworkMap` by default (`shared/management/client/grpc.go:1093`, `:1108-1113`; `shared/management/grpc/sync_message_versions.go:10-16`).
  - When the server supports that version, `SyncResponse.Version == 1`, `NetworkMap` (field 5) is **empty**, and the data is in `NetworkMapEnvelope` (`shared/management/proto/management.proto:164-170`).
  - The engine decodes the envelope locally with `nbnetworkmap.EnvelopeToNetworkMap(ctx, env, localPubKey, dnsDomain, skipRouteFW)` (`engine.go:1062-1090`, `shared/management/networkmap/envelope.go:43`). **The persisted object is the raw `update`**, so the consumer must run the same decode.
  - The package is already in embed's dependency graph. Only `full` envelopes are decoded today; there is no delta handling in the client (grep for `GetDelta` returns nothing).
  - embed does not expose `SyncMessageVersion`. It exists in `profilemanager.ConfigInput` (`config.go:102`, `:877-881`), so a fork or patch could pin it to 0 (Base) to receive a legacy `NetworkMap`.

### 3.2 Callbacks and listeners (VERIFIED)

The status recorder `peer.Status` has:
- `SubscribeToStateChanges() (id, <-chan struct{})` (`client/internal/peer/status.go:1475-1500`)
- `SetConnectionListener(Listener)` with `OnStateChanged`, `OnAddressChanged` and `OnPeersListChanged` (`status.go:1316`, `client/internal/peer/listener.go:22-40`)
- `SubscribeToEvents()` (`status.go:1427`)
- `SubscribeToPeerStateChanges` (`status.go:813`)
- `BumpNetworksRevision` on route changes (`status.go:1527-1537`)

**None of these are reachable through embed.** `Client.recorder` is unexported (`embed.go:55`) and there is no accessor. Through the public API, Design 1 can only **poll** `Status()` or `GetLatestSyncResponse()`.

A one-line fork accessor such as `func (c *Client) Recorder() *peer.Status` would unlock push notifications (INFERRED).

### 3.3 Where each piece of data lives (VERIFIED, `shared/management/proto/management.proto`)

| Data | Location |
|---|---|
| Own overlay IP / FQDN | `NetworkMap.peerConfig.address` (CIDR string), `.address_v6` (16 B + 1 B prefix length), `.fqdn`, `.dns`, `.mtu` (`:414-438`). Also `peer.FullStatus.LocalPeerState{IP, IPv6, FQDN}` (`status.go:131-139`). |
| Peers | `NetworkMap.remotePeers[]` and `offlinePeers[]`, type `RemotePeerConfig{wgPubKey, allowedIps[] (overlay /32 and /128), fqdn, agentVersion, lazyState}` (`:461`, `:470`, `:547-563`). Runtime view: `FullStatus.Peers[]State{IP, IPv6, PubKey, FQDN, ConnStatus, Relayed, ...}` (`status.go:67-90`). |
| Routes | `NetworkMap.Routes[] Route{ID, Network (prefix string), NetworkType, Peer (routing peer key), Metric, Masquerade, NetID, Domains[] (domain routes), keepRoute, skipAutoApply}` (`:657-668`). Exit nodes are routes with Network `0.0.0.0/0` (and a synthesized `::/0` pair, `routemanager/manager.go:770-780`). |
| DNS | `NetworkMap.DNSConfig{ServiceEnable, NameServerGroups[], CustomZones[]}` (`:671-676`). `CustomZone{Domain, Records[]SimpleRecord{Name, Type, Class, TTL, RData}, SearchDomainDisabled, NonAuthoritative}` (`:679-695`). `NameServerGroup{NameServers[]{IP, NSType, Port}, Primary, Domains[], SearchDomainsEnabled}` (`:698-711`). |
| Session deadline | `SyncResponse.sessionExpiresAt` (3-state) (`:155-162`). |
| Posture checks | `SyncResponse.Checks` (`:150-151`). |

### 3.4 Does embed apply client routes in netstack mode? (VERIFIED)

Yes, as **WireGuard AllowedIPs only**:
- `useNoop := netstack.IsEnabled() || DisableClientRoutes` makes the OS route ref-counters no-ops (`client/internal/routemanager/manager.go:151-152`).
- `isRouteSupported` accepts all prefixes in netstack mode, including defaults (`manager.go:703-715`).
- Unless `DisableClientRoutes` is set, `updateClientNetworks` still runs, choosing the routing peer per HA group and adding the prefix to that peer's AllowedIPs (`manager.go:452-469`).

So `client.Dial(ctx, "tcp", "10.1.2.3:443")` to a routed network works. Exit nodes are auto-selected unless `skipAutoApply`, and only one exit node at a time (`manager.go:744-762`). There is no embed API to change the selection.

`DisableClientRoutes=true` skips all of this: no AllowedIPs for routed networks and no selection (`manager.go:452`, `:925`).

### 3.5 Domain routes in the official client (VERIFIED)

`HandlerFromRoute` chooses `dnsinterceptor` (when management sets "new DNS route" mode) or the legacy `dynamic` handler (`client/internal/routemanager/client/client.go:1158-1180`).

`DnsInterceptor`:
1. Registers the route's domains on the NetBird DNS server at `PriorityDNSRoute=100` (`routemanager/dnsinterceptor/handler.go:79-82`, `client/internal/dns/handler_chain.go:21-26`).
2. Forwards **all** query types for those names to the routing peer's DNS forwarder (`handler.go:219-250`). In netstack mode it goes through the netstack (`handler.go:576-592`).
3. Adds the returned A/AAAA as AllowedIPs on the current routing peer (`handler.go:182-198`).

**Implication:** domain routes only work if the app resolves those names through NetBird's DNS (§4). If sing-box resolves them elsewhere and then dials the IP, the IP has no AllowedIPs entry and the traffic is dropped (INFERRED).

---

## 4. DNS

### 4.1 Built-in DNS in netstack mode (VERIFIED)

- The engine always creates a DNS server (`engine.go:2308-2346`). In userspace-bind mode it uses `NewServiceViaMemory` (`client/internal/dns/server.go:229-231`).
  - The runtime IP is the overlay network's last IP, port 53 (`client/internal/dns/service_memory.go:29-41`).
  - It installs **uspfilter UDP and TCP packet hooks** for `dnsIP:53` on the FilteredDevice. The UDP hook parses the packet and serves it via `dns.ServeMux`. TCP goes to a lazily started mini gVisor TCP DNS server (`service_memory.go:101-162`, `client/internal/dns/tcpstack.go:34-53`).
- The netstack TUN's configured DNS server is that same IP (`device_netstack.go:60`, `:70`). So packets from the gVisor stack to `dnsIP:53` are answered in memory, and `client.Dial(ctx, "udp", "<dnsIP>:53")` reaches the NetBird resolver.
- In netstack mode the host manager is a **noop**: "Netstack mode currently doesn't have a way to receive DNS requests" (`server.go:454-460`, `:751`). The noop has **no original nameservers**, so **no root fallback handler** is registered (`server.go:828-845`, `client/internal/dns/host.go:147-149`).
  - Names outside CustomZones, NS-group match domains and DNS routes resolve only if a **Primary** NameServerGroup exists. Otherwise the query fails (INFERRED from the handler chain; verify against `handler_chain.go`).
- The handler chain order is: MgmtCache 150, DNSRoute 100, Local (custom zones) 75, Upstream (NS groups) 50, Default 1, Fallback −100 (`handler_chain.go:21-26`).
- **Upstream NS queries on non-iOS use the host network, not the tunnel.** `upstream_general.go:39-54` uses netstack only on `js`, per its TODO. An NS group whose servers sit inside the overlay or behind a routing peer **fails in netstack mode on desktop** (VERIFIED code, INFERRED effect).
  - On iOS, `upstream_ios.go:44-83` picks a "private" client bound to the utun for overlay or routed upstreams. That path breaks in netstack mode (§2.4).

### 4.2 Forward to it, or reimplement? (INFERRED)

**Forwarding** sing-box DNS queries for NetBird names to `<dnsIP>:53` through `client.DialContext("udp"|"tcp", ...)` reuses:
- CustomZones, including peer FQDNs and `NonAuthoritative` fall-through,
- NS-group domain matching,
- the DNS-route interceptor. **This is required for domain routes to populate AllowedIPs (§3.5).**
- the management-domain cache.

**Reimplementing** from the sync response would duplicate that logic and would **break domain routes** unless sing-box also programs AllowedIPs, which it cannot do through embed.

The recommended split: a sing-box DNS transport that forwards **match domains** (CustomZone domains, NS-group `Domains`, `Route.Domains`) to the NetBird resolver. Names derived from the sync response set the match list. Everything else stays with sing-box's normal DNS. The caveat about tunnel-routed upstreams in §4.1 still applies.

### 4.3 What the official iOS client does (VERIFIED + DOCS)

**Go side:**
- Builds a `HostDNSConfig{Domains[]{Domain, MatchOnly, Disabled}, RouteAll, ServerIP, ServerPort}` (`client/internal/dns/host.go:39-50`, `:97-127`).
  - `RouteAll` is true if any NS group is Primary.
  - NS-group domains get `MatchOnly = !SearchDomainsEnabled`. Custom zones get `MatchOnly = SearchDomainDisabled`.
- Sends it as JSON to `IosDnsManager.ApplyDns` (`client/internal/dns/host_ios.go:38-46`).
- The fallback upstreams are hard-coded Quad9, Cloudflare and Google v4/v6 (`host_ios.go:24-36`).

**Swift side** (DOCS: `netbirdio/ios-client@5a7b2c0e`, `NetbirdNetworkExtension/PacketTunnelProviderSettingsManager.swift` lines 145-169, https://github.com/netbirdio/ios-client):
- `NEDNSSettings(servers: [serverIP])` with **`matchDomains = [""]`**, so *all* DNS goes to the NetBird resolver.
- Search domains are the non-matchOnly domains.
- The comment explains that unmatched queries go to the Go root fallback (Quad9/1.1.1.1/8.8.8.8) because iOS system DNS is unreliable while an exit node is toggled.

---

## 5. Auth

### 5.1 Mechanisms (VERIFIED)

**Setup key:**
- A UUID, checked with `uuid.Parse` (`auth.go:337-340`).
- Used only for **registration**, via `Register(setupKey, "", ...)`. Later starts log in with the WG key alone (Login sends sysinfo and the SSH pubkey, `auth.go:327-332`).
- Setup-key peers have no session expiry. The proto comments say expiry is "explicit 'expiry disabled' or peer is not SSO-registered" (`management.proto:155-162`).

**JWT** (`Options.JWTToken`):
- Passed to `Register(…, jwtToken, …)` only when the plain Login returns PermissionDenied (`auth.go:216-221`). This happens on first registration and on re-login after expiry.
- The **token kind is decided by management's IdP config.** The client uses `TokenInfo.GetTokenToUse()`, which returns the **ID token if `UseIDToken`, otherwise the access token** (`client/internal/auth/oauth.go:81-86`).
- The client checks the `aud` claim against the provider `Audience`, falling back to `ClientID` for PKCE (`pkce_flow.go:323-331`, `util.go:32-71`). The device flow requires `Audience` to be set (`device_flow.go:52-56`, `:302`).
- An embedder must therefore obtain the same token type and audience that management's `GetPKCEAuthorizationFlow` / `GetDeviceAuthorizationFlow` advertise (`auth.go:247-324`).
- Management validates the token server-side (INFERRED; the server code was not reviewed here).

**SSO flows** (`client/internal/auth`):
- **PKCE authorization code** (`pkce_flow.go`):
  - S256 challenge (`:153-154`).
  - The redirect URL is chosen from management-supplied `RedirectURLs`, the first one with a free local port (`:98-122`).
  - A **loopback HTTP server** receives the code (`:205-275`).
  - `prompt=login` unless disabled (`:163-165`). Login hint supported.
  - Used by `GetOAuthFlow` first, falling back to device flow on NotFound/Unimplemented (`auth.go:145-180`, `oauth.go:102-114`).
- **Device code** (`device_flow.go`): RFC 8628 polling (`:141-300`). Forced on Linux/FreeBSD headless (`oauth.go:88-90`).

### 5.2 How the iOS app logs in (VERIFIED + DOCS)

**Main-app path:**
- `NetBirdSDK.NewAuth(cfgPath, mgmURL, fetcher)` loads or creates the config in the **App Group** container (`client/ios/NetBirdSDK/login.go` `NewAuth`, comments around "DirectUpdateOrCreateConfig").
- `LoginWithDeviceName` / `LoginInteractive`:
  1. Calls `IsLoginRequired`.
  2. Runs PKCE or device flow, with `URLOpener.Open(url, userCode)` handing the URL to Swift.
  3. Takes `GetTokenToUse()` and calls `authClient.Login(ctx, "", jwt)`, which registers the peer.
  4. Calls `OnLoginSuccess` (`login.go` `login()` / `foregroundGetTokenInfo`).
- The **WG private key and config file are the shared state**. The extension later runs `NewClient(cfgFile, stateFile, ...)` and `Run(fd, ...)` and logs in with the key only.
- `Run` deliberately does no login pre-flight (`client/ios/NetBirdSDK/client.go:198-211`).

**Extension path:**
- `Client.LoginForMobile()` creates the OAuth flow **inside the extension** and returns `VerificationURIComplete` to the app. A goroutine `WaitToken`s, then calls `Login(ctx, "", jwt)` and sets `loginComplete` (`client.go:521-585`).
- The app polls `IsLoginComplete`. DOCS: the Swift `PacketTunnelProvider` handles the `"Login"` provider message by calling `adapter.login()` (`ios-client` `PacketTunnelProvider.swift` 505-546, 1129-1137).

**JWTs are not persisted.** Only the WG key and config are. The JWT is single-use, for registration or re-authentication.

### 5.3 Expiry (VERIFIED)

- Management sends `sessionExpiresAt` on Login and Sync. The engine applies it with `ApplySessionDeadline` (`connect.go:526`, `client/internal/engine_authsession.go:34-60`). `sessionwatch` raises UI warnings at lead times (`client/internal/auth/sessionwatch/watcher.go:1-20`).
- On expiry, management answers Login with `PermissionDenied "peer login has expired"` (`auth.go:30`, `:529-535`). The run loop stops with `StatusNeedsLogin` (§1.2).
- The extend-session RPC exists as `Engine.ExtendAuthSession(ctx, jwt)` (`engine_authsession.go:83-97`). **It is not exposed by embed.**
- Interactive re-login requires a new JWT from the user's IdP, through a browser or device code.

### 5.4 What `JWTToken` in embed expects

A raw JWT string (ID or access token per management's `UseIDToken`, with matching audience). It is used only on the registration or re-auth path (`auth.go:208-244`).

There is **no refresh-token handling** anywhere. TokenInfo carries `RefreshToken` (`oauth.go:53-62`), but it is unused for NetBird session extension (INFERRED from grep).

---

## 6. iOS SDK (`client/ios/NetBirdSDK`) compared with embed

| Aspect | iOS SDK | embed |
|---|---|---|
| Entry | `Client.Run(fd, ifName, envList)` leads to `ConnectClient.RunOniOS(fd, listener, dnsManager, stateFile, cacheDir, logPath)` (`client.go:167-224`, `connect.go:188-210`) | `Start` leads to `ConnectClient.Run`, then `run(MobileDependency{})` (`connect.go:155-160`) |
| TUN | utun **fd** from NEPacketTunnelProvider. `unix.Dup`, nonblock, `CreateTUNFromFile` (`device_ios.go:48-102`). Swift finds the fd by scanning for the utun control socket (DOCS: `NetBirdAdapter.swift:127-158`). | gVisor netstack (desktop/Android). Broken on iOS (§2.4). |
| OS name/version | Passed from Swift `UIDevice.systemName` / `.systemVersion` into ctx keys (`client.go:183-187`; DOCS `NetbirdKit/Device.swift:11-25`) | Not settable (§8) |
| Network change | `SetNetworkAvailable(bool)` and `NotifyNetworkChange()` through `netevents.Manager`, which gates reconnect loops and sweeps stale management/signal/relay connections (`client.go:226-243`). Swift feeds them from `NWPathMonitor` (DOCS `PacketTunnelProvider.swift:589`, `:675`, `:684`). | Not available. `netMgr` is nil and the network monitor is off in netstack mode (§1.2). |
| DNS | `IosDnsManager.ApplyDns(json)` gives Swift NEDNSSettings (§4.3) | Noop host manager |
| Routes to Swift | `NetworkChangeListener.OnNetworkChanged("p1,p2,...")`, `SetInterfaceIP`, `SetInterfaceIPv6` (`client/internal/listener/*.go`). Fed by `systemops_ios.go` AddVPNRoute/RemoveVPNRoute and `notifier_ios.go` (batched on main, `:41-58`). Swift sets `includedRoutes` (DOCS `PacketTunnelProviderSettingsManager.swift:393-428`, MTU 1280 at `:432`). | — |
| Route selection | `GetRoutesSelectionDetails` / `SelectRoute` / `DeselectRoute` (`client.go:595-810`) | Not exposed |
| Memory | `debug.SetGCPercent(5)` with the comment "iOS only allows 50MB of memory for the extension" (`connect.go:196-197`). `runtime.GC()` after each peer connects (`client/internal/peer/conn.go:908-910`). Disk-backed sync store (`syncstore/factory_ios.go`). Smaller conntrack caps 4096/2048/512 (`client/firewall/uspfilter/conntrack/defaults_mobile.go:1-13`). Smaller gVisor forwarder windows on iOS (`client/firewall/uspfilter/forwarder/forwarder.go:164-167`). **No `SetMemoryLimit` / GOMEMLIMIT anywhere** (grep). | Only `Performance.PreallocatedBuffersPerPool` / `MaxBatchSize` (process-global) |
| Env knobs | `EnvList` exports `NB_FORCE_RELAY`, `NB_LAZY_CONN`, `NB_LAZY_CONN_INACTIVITY_THRESHOLD` (`env_list.go:33-47`) | Process env |
| ICE iface filter | Prefix blacklist (`utun`, `wg`, `ts`, …, `profilemanager/config.go:60-63`) is **disabled on iOS** (`client/internal/stdnet/filter.go:19`). Only the WireGuard detector applies. | Same code. Under GOOS=ios, sing-box's own utun may become an ICE host candidate (INFERRED risk). |

---

## 7. Outbound sockets and custom dialers

| Traffic | Transport | Dialer | Cite |
|---|---|---|---|
| Management | gRPC over TCP, TLS if https. WithBlock, keepalive 30 s. | `nbnet.NewDialer().DialContext` (non-root Linux uses plain `net.Dialer`) | `client/grpc/dialer.go:31-65`, `client/grpc/dialer_generic.go:23-59` |
| Signal | gRPC, same `CreateConnection` | same | `connect.go:806-824` |
| Relay | **QUIC** (quic-go, UDP via `nbnet.ListenUDP`) **and WebSocket** (coder/websocket over `nbnet.NewDialer`), raced | nbnet | `shared/relay/client/dialer/quic/quic.go:59-75`, `dialer/ws/ws.go:103-130`, `dialer/race_dialer.go:30-118`; `NB_RELAY_TRANSPORT` env (`shared/relay/client/transport.go:20`) |
| STUN/TURN probes | UDP via `nbnet.NewListener().ListenPacket`, TCP TURN via `nbnet.NewDialer` | nbnet | `client/internal/relay/relay.go:275-281` |
| ICE (pion fork `github.com/netbirdio/ice/v4`) | host/srflx/relay candidates via `stdnet.Net` (nbnet listener/dialer) | nbnet | `client/internal/stdnet/{listener,dialer}.go`, `client/internal/engine_stdnet.go:9-11` |
| WireGuard plus ICE UDP mux | One UDP socket on WgPort (`StdNetBind` + `UniversalUDPMux`). Options set through `wgbackend.ControlFns`. | ControlFns | `client/iface/bind/ice_bind.go:76-93`, `client/iface/bind/control.go:9-14` |
| NAT-PMP/UPnP/PCP | go-nat | default | `client/internal/portforward/manager.go:65-90` |
| Metrics push / flow logs | HTTP / gRPC when enabled | default | §1.2 |

**Custom dialer and interface binding:**
- There is **no public dialer injection** in embed.
- `nbnet.Dialer` and `ListenerConfig` set `Control = applyBoundIfToSocket` on darwin, and **also on GOOS=ios** because the files are `_darwin` without an `!ios` tag (`client/net/dialer_init_darwin.go:3-5`, `client/net/listener_init_darwin.go:3-5`).
  - It applies `IP_BOUND_IF` / `IPV6_BOUND_IF` to the interface stored by the exported `nbnet.SetBoundInterface(af, *net.Interface)` (`client/net/net_darwin.go:37-52`, `:149-175`).
  - On iOS `AdvancedRouting()` is always true (`client/net/env_mobile.go:13-15`), so **calling `nbnet.SetBoundInterface` from sing-box would scope management, signal, relay-WS and TURN/STUN sockets to the physical interface** (INFERRED, from the code path).
  - On iOS, `nbnet.ListenUDP`/`DialUDP` are plain `net.ListenUDP`/`DialUDP` without Control (`client/net/listen_ios.go:9-11`, `dial_ios.go:7-13`). **Relay-QUIC is not covered.**
  - WG/ICE UDP can be covered by appending to `*wgbackend.ControlFns`. `nbnet.NewListener().Control` is already appended at init (`bind/control.go:9-14`), so `SetBoundInterface` covers it too.
- `SO_MARK` (fwmark) is Linux-only (`client/net/fwmark.go`, `NB_SKIP_SOCKET_MARK`).
- Generic hooks `client/net/hooks.AddWriteHook` / `AddCloseHook` exist for route-exclusion bookkeeping, not for socket control (`client/net/hooks/hooks.go:20-72`). The non-iOS `Dialer.DialContext` bypasses them in netstack mode (`client/net/dialer_dial.go:19-24`, `client/net/env.go:20-23`).

**Network monitor:**
- On darwin it watches the routing socket for default-route changes (`client/internal/networkmonitor/check_change_darwin.go`).
- On iOS and Android it is a stub returning "not supported" (`monitor_mobile.go:1-24`).
- In netstack mode the engine never starts it (`engine.go:2519-2523`). `NetEventsFor` also returns nil in netstack mode (`client/internal/network_change.go:440-446`).
- Recovery after a network change in embed therefore relies on gRPC keepalive and stream errors, relay health checks and ICE timeouts (INFERRED).

---

## 8. System info / posture (VERIFIED)

`PeerSystemMeta` (`management.proto:261-284`) carries:
- hostname, goOS, kernel, core, platform, OS
- netbirdVersion, uiVersion
- kernelVersion, OSVersion
- networkAddresses
- serial/product/manufacturer, hardware UUID
- environment
- files (process checks)
- `Flags{rosenpass…, disableClientRoutes, disableServerRoutes, disableDNS, disableFirewall, blockLANAccess, blockInbound, lazyConnectionEnabled, SSH flags, disableIPv6, remoteJobsAllowed, serverVNCAllowed}` (`:218-247`)
- capabilities, syncMessageVersion, certificateProofs

It is built in `shared/management/client/grpc.go:1040-1113`.

**Under GOOS=ios** (`client/system/info_ios.go:20-45`):
- `Kernel` and `OS` come from ctx `OsNameCtxKey`, **default literal `"sysName"`**.
- `OSVersion` and `KernelVersion` come from ctx `OsVersionCtxKey`, **default `"swVersion"`**.
- `Platform` is `"unknown"`. `GoOS` is `"ios"`.
- Hostname comes from `DeviceName`, default `"hostname"`.
- Network addresses are listed without MACs.
- `UIVersion` comes from gRPC outgoing metadata `user-agent` with prefix `netbird` (`client/system/info.go:158-171`). Nothing sets it on this path, so it is empty.

**Under darwin (macOS):** uname, `sw_vers`, and `ioreg` serial/model (`info_darwin.go:26-74`). `exec` is unavailable inside the iOS sandbox, but that file is not used for GOOS=ios.

**`NetbirdVersion`** is `version.version`, default **`"development"`**, replaced only by ldflags `-X github.com/netbirdio/netbird/version.version=…` (`version/version.go:11-25`, `:35-37`).

**What embed sets:**
- DeviceName only (`embed.go:298`).
- It **cannot** set OS name/version or UI version. A sing-box iOS build would therefore report `OS="sysName"`, `OSVersion="swVersion"`, `NetbirdVersion="development"`.

**Effects on posture checks:**
- An OS-version check for `ios` parses `OSVersion` (`shared/management/networkmap/nmdata/posture_os_version.go:28-46`). It fails or errors on `"swVersion"` (INFERRED).
- A NetBird-version check compares `>= MinVersion` (`nmdata/posture_nb_version.go:12-26`). "development" is likely to fail (INFERRED).

**Policy note:** reporting an honest identity means:
- set the real OS name and version, which needs a fork hook to put `OsNameCtxKey`/`OsVersionCtxKey` into the Start ctx,
- keep `NetbirdVersion` as the true linked library version or a clearly distinct string,
- leave UIVersion empty or set it to something like `sing-box/<ver>`, never `netbird-ios/...`.

Setting the version ldflag to the linked NetBird module version is arguably honest because it is the engine version. Choosing the version string is a policy decision (INFERRED).

---

## 9. go.mod and the dependency footprint

**Toolchain:** `go 1.26.0`, `toolchain go1.26.10` (`go.mod:3`, `:7`).

**`replace` directives** (`go.mod:374-378`). Replace directives in a dependency's go.mod are **ignored by consumers**:
- `github.com/cloudflare/circl => codeberg.org/cunicu/circl v0.0.0-20230801113412-fec58fc7b5f6`. **Required by embed:** `cunicu.li/go-rosenpass v0.5.42` imports `circl/kem/mceliece/mceliece460896` (`go-rosenpass/crypto.go:11-13`). That package **does not exist in upstream circl v1.6.3 or v1.6.5** (`kem/` contains only frodo, hybrid, kyber, mlkem, schemes, sike, xwing; VERIFIED in the module cache). Rosenpass's own go.mod has the same replace (`go-rosenpass/go.mod:43-45`). **sing-box must copy this replace, and it pins all of sing-box to a 2023-era circl fork.** Check for conflicts with any circl user in sing-box (ECH/HPKE, etc.).
- `github.com/mailru/easyjson => github.com/netbirdio/easyjson v0.9.0`. Not in embed's iOS graph.
- `github.com/wailsapp/wails/v3 => github.com/netbirdio/wails/v3 …`. UI only.

**Forks referenced by import path** (no replace needed):
- `github.com/netbirdio/wireguard-go v0.0.0-20261021152105-0de46b309cdb` (`go.mod:97`)
- `github.com/netbirdio/ice/v4 v4.0.0-20261021152109-d0e5dfacb548` (`:94`)
- `github.com/netbirdio/go-nat`

**Versions on main** (v0.84.1 in parentheses where different):

| Module | Version |
|---|---|
| gvisor.dev/gvisor | v0.0.0-20260219192049-0f2374377e89 (`:153`) |
| netbirdio/wireguard-go | as above. golang.zx2c4.com/wireguard 20231211153847-12269c276173 is indirect only; embed links only `wireguard/wgctrl` v0.0.0-20241231184526-a9ab2273dd10. |
| pion/stun/v3 | v3.1.0 |
| pion/transport/v3 | v3.1.1 |
| pion/turn/v4 | v4.1.1 (v0.84.1: turn/v3 v3.0.1 direct plus v4 indirect, stun/v2, transport/v2, dtls/v2) |
| pion/dtls/v3 | v3.0.9 |
| pion/mdns/v2 | v2.0.7 |
| pion/logging | v0.2.4 |
| pion/randutil | v0.1.0 |
| golang.org/x/net | v0.60.0 (v0.58.0) |
| golang.org/x/crypto | v0.57.0 (v0.55.0) |
| golang.org/x/sys | v0.48.0 (v0.47.0) |
| google.golang.org/grpc | v1.85.0 (v1.80.0) |
| google.golang.org/protobuf | v1.36.12 |
| quic-go | v0.64.0 |
| coder/websocket | v1.8.15 (v1.8.14) |
| miekg/dns | v1.1.72 |
| cenkalti/backoff/v4 | v4.3.0 |

**Dependency graph** (read-only `go list -deps`; the tree stayed clean):
- `./client/embed` has **861 packages** on host darwin and **836 on `GOOS=ios GOARCH=arm64`**. 158 of the iOS packages are netbird's own. The iOS graph spans **90 modules**.
- **No `management/server`**. Only `shared/management/{proto,client,domain,networkmap,types,…}` and `upload-server/types`.
- Heavy or unexpected packages, with the importer that pulls each in:

| Package | Pulled in by |
|---|---|
| **aws-sdk-go-v2 (≈52 pkgs) + smithy-go** | `libdns/route53`, via `caddyserver/certmagic`, via `github.com/netbirdio/netbird/encryption` |
| **certmagic, acmez, zerossl, zap** | `encryption` |
| prometheus client_golang | `client/internal/metrics` |
| google/go-tpm | `client/internal/tpm` |
| gliderlabs/ssh, pkg/sftp, creack/pty | `client/ssh/server` |
| things-go/go-socks5 | `client/iface/netstack` |
| huin/goupnp, koron/go-ssdp, jackpal/go-nat-pmp | `netbirdio/go-nat` (portforward) |
| quic-go | relay QUIC |
| gvisor (42 pkgs) | wireguard-go netstack, `client/internal/dns` (tcpstack), `uspfilter/forwarder` |
| cloudflare/circl (fork) | rosenpass |
| zeebo/blake3, klauspost/compress, grpc-gateway, google/gopacket | various |

These are all linked into the NE binary (INFERRED for binary size and memory).

---

## Implications for a sing-box netbird endpoint

### Design 1: wrap `client/embed`

1. **On iOS (GOOS=ios) embed netstack mode panics or fails out of the box** (§2.4). A patched NetBird fork is unavoidable. The 4 small edits in §2.4 are the minimum. The same fork should also add:
   - `Recorder()` or listener access (§3.2),
   - OS name/version context keys (§8),
   - a SyncMessageVersion option or envelope decode (§3.1),
   - route selection (§3.4),
   - optionally ExtendAuthSession (§5.3).

   Once a fork is needed anyway, the cost difference between Design 1 and Design 2 shrinks.
2. **Data plane:** sing-box outbound means `client.DialContext(ctx, "tcp"|"udp", ip:port)`. ICMP works through `"ping4"`/`"ping6"` (§2.3). Inbound means `ListenTCP`/`ListenUDP` on the IPv4 overlay only. Traffic is limited to overlay IPs, routed prefixes, and the exit node if one is auto-selected (§3.4).
3. **DNS:** forward NetBird match domains to `<lastIP>:53` through `client.DialContext` (§4.2). This is mandatory for domain routes. Use `NetworkMap.DNSConfig`, CustomZones and `Route.Domains` from the decoded sync response to build the match list. Do not rely on netstack-mode NS upstreams that are only reachable through the tunnel (§4.1).
4. **State and notification:** poll `GetLatestSyncResponse` (decoding `NetworkMapEnvelope` when `Version==1`) and/or `Status()`. Status runs network probes, so poll sparingly (§1.2, §3.1). Detect NeedsLogin by watching `Status().ManagementState` and `ErrEngineNotStarted` (§1.2).
5. **Startup:** `Start` blocks until management login plus engine up, not until peers connect. It fails fast if management is unreachable at start, roughly 10-40 s for the gRPC dial and up to 2 min for login backoff (§1.2). sing-box should keep its own retry around `New`+`Start`.
6. **Process-global side effects:** env vars, logrus, wireguard-go buffer knobs, `nbnet` bound interface. They conflict with running more than one NetBird endpoint per process, or with differing options per endpoint (INFERRED).
7. **Underlay binding:** `nbnet.SetBoundInterface` plus `wgbackend.ControlFns` give `IP_BOUND_IF` scoping for most sockets on iOS. Relay-QUIC UDP (`nbnet.ListenUDP` on iOS) is not covered (§7).
8. **Network changes:** embed has no hook. Either fork in `WithNetEvents` and expose `SetNetworkAvailable` / `NotifyNetworkChange` as the iOS SDK does (§6), or Stop/Start on major path changes.
9. **Memory:** expect a large binary and heap (aws/certmagic/prometheus/gvisor/quic-go plus sing-box). The official app relies on `SetGCPercent(5)` and a disk sync store. Consider `debug.SetMemoryLimit` plus `Performance.PreallocatedBuffersPerPool` (INFERRED).
10. **Auth:** the setup key is simplest and never expires. SSO needs a host-app flow, PKCE loopback or device code, that yields a JWT for embed's `JWTToken`. Only the WG key needs persisting, so use `ConfigPath` in the App Group. An expired SSO session requires a new interactive JWT (§5).

### Design 2: TUN injection (fork)

- No public hook exists (§2.5). Add a device type that wraps a caller-supplied `wgbackend.TUN`, where sing-box's gVisor link endpoint is adapted to wireguard-go's batch `tun.Device`.
- Branch on it in `iface_new*.go`. `GetNet()` returns nil, and DNS answers come from the in-memory filter hook, which works because the DNS service hooks the FilteredDevice rather than a netstack.
- Reuse the iOS guards from §2.4. With a real (virtual) TUN, the official iOS-style data path applies:
  - routes arrive through `NetworkChangeListener.OnNetworkChanged` (`systemops_ios.go`, `notifier_ios.go`), which a fork could repurpose to feed sing-box route rules,
  - DNS config arrives through `IosDnsManager.ApplyDns` JSON (§4.3).
- Domain routes keep working only if DNS for those names reaches `<lastIP>:53` through the injected TUN.
- The upstream resolver's private/utun binding (`upstream_ios.go`) must use the netstack or the injected path instead.

---

## Open questions

1. Does sing-box (or its deps) use `github.com/cloudflare/circl` packages that the 2023 `cunicu/circl` fork lacks? If yes, rosenpass must be patched out of the build, since `EnableRosenpass` is optional but the import is unconditional through `client/internal/rosenpass`, or circl must be vendored with both APIs.
2. Behaviour of netstack-mode NetBird DNS for non-matched names without a Primary NS group. Is it NXDOMAIN or SERVFAIL? This was inferred from the absence of a fallback handler and should be verified in `handler_chain.go` or by a test.
3. Does the management server ship `NetworkMapEnvelope` (Version 1) by default on NetBird Cloud today? This decides whether the consumer must decode the envelope or can pin SyncMessageVersion=0.
4. Exact gVisor API drift between `gvisor.dev/gvisor@20260219` (netbird) and sing-box's `github.com/sagernet/gvisor`. Both can coexist because they are different module paths, at the cost of binary size (INFERRED). Design 2 needs an adapter between the two `tcpip` type universes, or a packet-level `tun.Device` boundary (bytes only), which avoids sharing types.
5. Memory high-water mark of embed in an NE next to sing-box's Tailscale endpoint. This needs measurement, because the 50 MB comment in `connect.go:196` is the only in-repo datum.
6. Whether `nbnet.SetBoundInterface` on iOS is safe to call from the embedder: it is a global that the darwin routemanager also writes, but `systemops_darwin.go` is unused on iOS (INFERRED). Also how to cover relay-QUIC sockets.
7. Whether management treats `NetbirdVersion="development"` peers specially (version posture checks, dashboard update prompts), and what version string the policy accepts for a third-party embedder.
8. Whether the ICE prefix blacklist being disabled on iOS (`stdnet/filter.go:19`) causes sing-box's own utun address to be advertised as a host candidate inside the shared NE.
