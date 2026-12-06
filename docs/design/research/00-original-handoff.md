# Handoff: NetBird endpoint for sing-box (iOS multi-overlay VPN)

> Original brief written by Kyujin before the research session (2026-12-06). Kept verbatim as the
> source of requirements. Facts in it marked as ASSUMPTIONS are re-checked in research/01–05.

This is the original project brief. It covers the goal, the decisions made so far, which facts are verified and which are assumptions, and a phased plan. Each phase has acceptance criteria.

---

## 1. Goal

On one iPhone, be connected to three overlay networks **at the same time** from a single iOS VPN slot:

| Network | Owner | Current client |
|---|---|---|
| NetBird | Company (management server may be self-hosted, SSO likely) | Official NetBird iOS app |
| Tailscale | Personal tailnet | Official Tailscale iOS app |
| Plain WireGuard | Personal | Official WireGuard iOS app |

iOS allows only one active packet-tunnel VPN, so the three official apps can't run together. The plan is to fork **sing-box** and add a **NetBird endpoint** next to its existing Tailscale and WireGuard endpoints. The whole thing then runs as one `NEPacketTunnelProvider`, using the sing-box-for-apple app shell.

Nothing runs off the phone apart from each network's own control and relay servers: Tailscale coordination and DERP, NetBird management, signal and relay, and the WireGuard server.

### Non-goals (for now)
- App Store distribution. Personal sideload via Xcode or TestFlight only.
- Upstreaming to SagerNet. Possible later, but don't design around it.
- Android or desktop GUI. A macOS CLI build is used only as a dev harness.

### Hard constraint: network isolation
Traffic must **never** be forwarded between overlays. A packet or connection that arrives from one endpoint must not be routed out through another. The company network must not become reachable from the personal tailnet, or the other way round. Enforce this in config (route rules matching on inbound endpoint → reject), and add a test for it. Also set NetBird `BlockInbound` unless inbound is specifically needed.

---

## 2. Background research (Dec 2026)

### 2.1 NetBird `client/embed` (VERIFIED from pkg.go.dev docs)
Package `github.com/netbirdio/netbird/client/embed`, BSD-3-Clause. It runs a NetBird peer inside a Go program. Userspace (netstack) mode is the default.

`Options` fields of interest:
- Auth: `SetupKey`, `JWTToken`, `PrivateKey`, `ManagementURL`, `DeviceName`
- Persistence: `ConfigPath`, `StatePath` (empty means in-memory in netstack mode)
- Behaviour: `NoUserspace` (needs root, so **don't use**), `DisableClientRoutes`, `DisableIPv6`, `BlockInbound`, `BlockLANAccess`, `LazyConnectionEnabled *bool`, `WireguardPort *int`, `MTU *uint16` (default 1280), `DNSLabels`, `NATExternalIPs`, `Performance`, `EnableRosenpass`, `PreSharedKey`
- Logging: `LogOutput io.Writer`, `LogLevel`

`Client` methods of interest:
- `New(Options)`, `Start(ctx)` (blocks until the engine is up or fails), `Stop(ctx)`
- `Dial` / `DialContext(ctx, network, addr) (net.Conn, error)` (userspace mode only)
- `ListenTCP(addr) (net.Listener, error)`, `ListenUDP(addr) (net.PacketConn, error)`
- `Status() (peer.FullStatus, error)`
- `GetLatestSyncResponse() (*mgmProto.SyncResponse, error)`: netmap, routes and DNS config live here
- `IdentityForIP(netip.Addr) (pubKey, fqdn string, ok bool)`
- `GetConfig()`, `SetLogLevel()`, `SetPerformance()`, `StartCapture()` (useful for debugging)

Not provided by `embed`:
- Any DNS resolver configuration API. NetBird DNS must be handled from the sync response (see Phase 2).
- A custom-dialer or bind-interface hook for NetBird's own control and ICE traffic.
- Any way to pass in a `tun.Device`. Packets aren't exposed, only sockets, so there's no ICMP.
- Any mention of iOS. NetBird's own iOS app uses a separate gomobile SDK path (`client/ios/...`).

`client/internal/...` **can't be imported** from outside the NetBird module because of Go's `internal` rule. A deeper integration needs a NetBird fork (Phase 5).

### 2.2 sing-box endpoints (VERIFIED from docs and internals write-up)
- An "endpoint" is a protocol with both inbound and outbound behaviour. Existing types include `wireguard` and `tailscale`, and possibly more in newer versions.
- The **Tailscale endpoint is the reference implementation** to copy:
  - It embeds `endpoint.Adapter` and holds a `*tsnet.Server` plus its own gVisor `*stack.Stack`.
  - `DialContext`: TCP via `gonet.DialTCPWithBind`, UDP via `gonet.DialUDP`; any other network returns an error.
  - Inbound: netstack flow handlers call `NewConnectionEx` / `NewPacketConnectionEx`. ICMP goes through `tun.ICMPForwarder`.
  - On each WireGuard reconfiguration (`onReconfig`), it atomically rebuilds a route-domain set and an IP set from every peer's AllowedIPs. These back `PreferredDomain()` and `PreferredAddress()`.
  - The tsnet `Dialer` is wired to sing-box's outbound dialer, `LookupHook` to the DNS router, and `HTTPClient` to sing-box's dialer, CA pool and NTP time.
- There is a `tailscale` DNS server type that references an endpoint tag, and DNS rules can use `preferred_by`.
- sing-box can forward TCP and UDP from L3 inbounds (TUN) to WireGuard and Tailscale endpoints at L3. A Design 1 NetBird endpoint won't get this.
- The Tailscale endpoint is only compiled into gVisor-enabled builds, behind build tags.

### 2.3 Prior art
- No existing NetBird support was found in sing-box or forks of it (searched Dec 2026).
- `netbird-embed` (Rust crate) wraps `client/embed` through Go C-shared FFI. That shows the package is usable outside NetBird's own apps.

### 2.4 ASSUMPTIONS (verify before relying on them)
- [ ] NetBird's `go.mod` has `replace` directives (wireguard-go fork, pion/ICE fork). Go ignores `replace` in dependencies, so the sing-box fork's `go.mod` must copy them.
- [ ] sing-box and NetBird pin incompatible versions or forks of shared modules (gVisor, wireguard-go, x/net, pion). Find out in Phase 0.
- [ ] The iOS Network Extension memory limit is roughly 50 MB on current iOS.
- [ ] Traffic from the NE process isn't routed into its own tunnel, so NetBird's control and ICE sockets go out the physical interface without special handling.
- [ ] NetBird's network monitor and ICE gathering work inside an iOS NE (Wi-Fi ↔ cellular handoff).
- [ ] The route-rule field is `preferred_by` (seen on DNS rules; confirm for route rules in the target sing-box version).
- [ ] Build tag names and the libbox build entry point (`cmd/internal/build_libbox`?). Check the sing-box Makefile.
- [ ] The sing-box license is GPLv3, possibly with an extra clause about using the name. Read LICENSE before naming the fork.

---

## 3. Architecture

```
┌──────────────── iPhone: NEPacketTunnelProvider (libbox / Go) ────────────────┐
│                                                                              │
│  utun ─► sing-box TUN inbound (gVisor/system stack)                          │
│             │                                                                │
│             ▼                                                                │
│        router ── preferred_by ──┬─► endpoint "ts"  (tailscale, tsnet)        │──► tailnet / DERP
│                                 ├─► endpoint "nb"  (NEW: netbird, embed)     │──► NetBird mgmt/signal/relay/peers
│                                 ├─► endpoint "wg"  (wireguard)               │──► personal WG server
│                                 └─► direct                                   │
│                                                                              │
│        DNS router: *.ts.net → ts DNS │ NetBird zones → nb DNS (NEW) │ local   │
└──────────────────────────────────────────────────────────────────────────────┘
```

Address-space note: Tailscale and NetBird both use 100.64.0.0/10 by default. Routing by `preferred_by` uses per-peer /32 sets plus advertised routes, so overlap is fine unless the **same IP** exists in both. Detect that, log a warning, and let NetBird win for company peers. Making it configurable is a later concern.

### Design 1 (current target): wrap `embed.Client`
L4 only (TCP and UDP sockets via `DialContext` / `ListenUDP`). No ICMP to NetBird peers. NetBird runs its own internal netstack, so there are two gVisor stacks in the process.

### Design 2 (later, optional): forked NetBird with an injected TUN device
Add an `embed.Options` field that accepts a `tun.Device` (or a packet read/write pair). Then attach it to sing-box's gVisor stack the same way the WireGuard endpoint does. This gives one netstack, ICMP and L3 forwarding. It needs a maintained NetBird fork.

---

## 4. Repos & layout

- Fork `github.com/SagerNet/sing-box` → new package `protocol/netbird/`, plus options in `option/netbird.go`, registered behind build tag `with_netbird`.
- Fork `github.com/SagerNet/sing-box-for-apple` for the iOS shell (Phase 3).
- Optional (Phase 5): fork `github.com/netbirdio/netbird` for the TUN-injection option.

Files to create in the sing-box fork (follow the Tailscale endpoint's file layout exactly):
```
option/netbird.go                 # NetBirdEndpointOptions (+ DNS server options)
protocol/netbird/endpoint.go      # Endpoint: lifecycle, Dial, ListenPacket, Preferred*
protocol/netbird/sync.go          # watch GetLatestSyncResponse → rebuild IP set / domain matcher
protocol/netbird/dns.go           # NetBird DNS server type (custom zones + nameserver groups)
protocol/netbird/stub.go          # !with_netbird registration stub (copy tailscale's pattern)
include/netbird.go / include/netbird_stub.go   # registry wiring, mirror tailscale
```

---

## 5. Target config (illustrative; field names to be finalized)

```json
{
  "endpoints": [
    { "type": "tailscale", "tag": "ts", "state_directory": "tailscale", "accept_routes": true },
    { "type": "wireguard", "tag": "wg",
      "address": ["10.100.0.2/32"], "private_key": "…",
      "peers": [{ "address": "wg.example.com", "port": 51820, "public_key": "…",
                  "allowed_ips": ["10.1.0.0/16"] }] },
    { "type": "netbird", "tag": "nb",
      "management_url": "https://netbird.company.example",
      "state_path": "netbird/state.json", "config_path": "netbird/config.json",
      "device_name": "my-iphone",
      "jwt_token": "", "setup_key": "",
      "block_inbound": true, "lazy_connection": true, "mtu": 1280 }
  ],
  "dns": {
    "servers": [
      { "type": "local", "tag": "local" },
      { "type": "tailscale", "tag": "ts-dns", "endpoint": "ts" },
      { "type": "netbird",   "tag": "nb-dns", "endpoint": "nb" }
    ],
    "rules": [
      { "preferred_by": "nb", "server": "nb-dns" },
      { "preferred_by": "ts", "server": "ts-dns" }
    ],
    "final": "local"
  },
  "route": {
    "rules": [
      { "inbound": ["ts", "nb", "wg"], "action": "reject" },
      { "preferred_by": "nb", "outbound": "nb" },
      { "preferred_by": "ts", "outbound": "ts" },
      { "ip_cidr": ["10.1.0.0/16"], "outbound": "wg" }
    ],
    "final": "direct"
  }
}
```
The first route rule is the isolation guard (section 1). Adjust its syntax to whatever sing-box actually supports for matching inbound traffic from an endpoint.

---

## 6. Phased plan

### Phase 0: dependency spike (do this first; it's the main go/no-go)
1. In the sing-box fork, `go get github.com/netbirdio/netbird@latest` and add a blank import of `client/embed` behind `with_netbird`.
2. Copy NetBird's `replace` directives into the fork's `go.mod`, if it has any.
3. Build with the full Apple tag set (tailscale + wireguard + gvisor + netbird) for `GOOS=darwin` and for `GOOS=ios GOARCH=arm64` (via the libbox build path).
4. Record every module conflict, which side forced it, and how it was resolved.

**Done when:** both targets compile. `DEVLOG.md` lists the conflicts found and how each was resolved, plus the binary size increase compared with upstream.

### Phase 1: NetBird endpoint on the macOS CLI
1. `option/netbird.go`: options mapping 1:1 onto `embed.Options`.
2. `protocol/netbird/endpoint.go`:
   - `Start`: create `embed.New`, call `Start(ctx)` with a timeout, in the post-start stage. Don't block sing-box startup indefinitely.
   - `Close`: `Stop(ctx)` with a deadline.
   - `DialContext(ctx, network, dst)` → `client.DialContext`.
   - `ListenPacket` → `client.ListenUDP`.
   - Pipe `LogOutput` into the sing-box logger.
3. `protocol/netbird/sync.go`: poll (or hook, if available) `GetLatestSyncResponse()`. Build an atomic `netipx.IPSet` from peer IPs and routed prefixes, and a domain matcher from DNS zones and match domains. Implement `PreferredAddress` / `PreferredDomain`. Skip `0.0.0.0/0` and `::/0` routes (exit nodes) unless explicitly enabled.
4. Implement inbound handling only if `block_inbound=false` (via `ListenTCP` / `ListenUDP` → `NewConnectionEx`). Low priority.

**Done when:** on macOS, one `sing-box run` joins the company NetBird and the personal tailnet together. `curl` to a NetBird peer's service and to a tailnet peer both succeed through the TUN inbound, and a test proves that cross-overlay forwarding is rejected.

### Phase 2: NetBird DNS
1. `protocol/netbird/dns.go`: a DNS server type bound to the `nb` endpoint.
   - Answer A and AAAA records from the sync response's custom zones (peer FQDNs).
   - Forward match-domain queries to the nameserver-group upstreams via `client.DialContext("udp", ns)`. Fall back to TCP when the response is truncated.
2. Confirm NetBird's search domains and match domains behave like the official client's.

**Done when:** peer FQDNs and company internal domains resolve through `nb-dns`, and nothing else leaks to it.

### Phase 3: iOS build and memory budget
1. Wire the fork into sing-box-for-apple (libbox). Use App Group storage for `state_path` / `config_path`.
2. Run with all three endpoints connected, using the **real** company netmap.
3. Measure the extension's memory use (Xcode memory gauge / `os_proc_available_memory`). Tune `GOMEMLIMIT`, GC percent, NetBird `Performance` buffers, `LazyConnectionEnabled`, and Tailscale settings.
4. Test Wi-Fi ↔ cellular handoff, sleep and wake, and on-demand reconnect.

**Done when:** steady-state memory has at least 20% headroom under the limit, the extension survives network handoffs, and all three overlays recover within 30 s.

### Phase 4: company sign-in
1. Find out the company's NetBird auth mode (setup key vs IdP/OIDC). Ask IT. This also covers the policy question in section 8.
2. If OIDC: run the authorization-code + PKCE (or device) flow in the containing app, pass the JWT to the extension through the App Group keychain, and handle login expiry with a re-auth prompt.
3. Check what system info the embedded client reports for posture checks.

**Done when:** first-time registration and re-auth after login expiry both work without a computer.

### Phase 5 (optional): Design 2
Only if L4-only causes real problems (ICMP, protocols other than TCP and UDP) or memory is tight. Fork NetBird, add TUN injection to `embed`, and attach it to sing-box's gVisor stack following the WireGuard endpoint pattern.

---

## 7. Testing notes
- Unit tests: building the routing table from a recorded `SyncResponse` fixture (redact keys), detecting same-IP collisions between `ts` and `nb`, and the isolation rule.
- Integration on macOS: a throwaway self-hosted NetBird (management + signal + relay via its Docker quickstart) and a throwaway tailnet or Headscale, so you aren't testing against the company network during development.
- Never commit real setup keys, JWTs, WireGuard private keys or Tailscale auth keys. Use `.env` / local config that's git-ignored.

---

## 8. Policy note (non-technical, but blocks Phase 4)
A home-built NetBird client on the company network needs IT sign-off. Points to raise with IT: the client is built from NetBird's own open-source `embed` package, inbound is blocked, and traffic between overlays is rejected on the device. Don't spoof official client identifiers or versions to pass posture checks.

---

## 9. References
- NetBird embed API: https://pkg.go.dev/github.com/netbirdio/netbird/client/embed
- sing-box endpoint docs: https://sing-box.sagernet.org/configuration/endpoint/
- sing-box Tailscale endpoint docs: https://sing-box.sagernet.org/configuration/endpoint/tailscale/
- sing-box Tailscale DNS server: https://sing-box.sagernet.org/configuration/dns/server/tailscale/
- sing-box Tailscale endpoint internals: https://singbox-internals.hidandelion.com/protocols/ssh-tor-tailscale.html
- Rust FFI wrapper of embed (prior art): https://docs.rs/crate/netbird-embed/latest
