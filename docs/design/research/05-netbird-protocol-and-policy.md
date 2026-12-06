# 05 — NetBird control-plane data model, routing/DNS semantics, and product/policy constraints

Scope: protocol, product, and policy behavior that a third-party NetBird peer (a sing-box endpoint wrapping
`github.com/netbirdio/netbird/client/embed`) must reproduce or respect. Embed's Go internals are covered elsewhere.

Sources: NetBird checkout at `NetBird checkout`, `main` @ `c6e0765ad`. The newest local tag is
`v0.84.0-rc.1`; the latest stable is v0.84.1. Docs are from https://docs.netbird.io, fetched 2026-12-06.
All paths below are relative to the NetBird repository root unless stated otherwise.

Evidence tags:
- **VERIFIED**: read in source at the cited file:line.
- **DOCS**: stated in the official docs at the cited URL.
- **INFERRED**: my reading or extrapolation; check it before relying on it.

---

## 1. Management protocol: what the client receives

Transport (VERIFIED, `shared/management/proto/management.proto:10-70`):
- gRPC `ManagementService`. Every payload is an `EncryptedMessage`, encrypted with WireGuard-key-based box encryption to the server key from `GetServerKey`.
- RPCs: `Login`, `Sync` (server stream), `SyncMeta`, `Logout`, `GetDeviceAuthorizationFlow`, `GetPKCEAuthorizationFlow`, `ExtendAuthSession`, and `Job` (remote debug bundles).
- `CreateExpose`, `RenewExpose` and `StopExpose` belong to the reverse-proxy "expose" feature.
- Signal (`shared/signal/proto/signalexchange.proto:9-13`) is `Send` plus `ConnectStream`. It carries encrypted ICE offer/answer/candidate messages, a mode, and Rosenpass config. Signal is a relay for peer negotiation only and holds no policy.

### 1.1 SyncResponse (`management.proto:132-168`)

| Field | Meaning | Client relevance |
|---|---|---|
| `netbirdConfig` (1) | STUN list, TURN list (user/password), Signal `HostConfig`, `RelayConfig{urls, tokenPayload, tokenSignature}`, `FlowConfig` (traffic-event export: url/token/interval/counters/exitNodeCollection/dnsCollection), `MetricsConfig`, `authToken` (opaque Signal/Relay auth) — `:332-390` | Infra endpoints; embed consumes them internally. |
| `peerConfig` / `remotePeers` / `remotePeersIsEmpty` (2–4) | **Deprecated**, superseded by `NetworkMap.*` | Ignore. |
| `NetworkMap` (5) | See 1.2 | Main state. |
| `Checks` (6) | Client-evaluated posture inputs: `Files` (paths to report exist/running for the process check), and `certificateChallenge{nonce, caCertificates}` — `:771-782` | Drives what the client reports back in `PeerSystemMeta.files` / `certificateProofs`. |
| `sessionExpiresAt` (7) | 3-state SSO session deadline (unset = keep, zero = no expiry, timestamp = new deadline) — `:152-159` | UI "session expires in…" and re-auth prompting. |
| `NetworkMapEnvelope` (8) | Component-based map (raw peers/groups/policies/routes; client runs `Calculate()` locally) for peers that advertise `PeerCapabilityComponentNetworkMap` — `:161-165, 898-1006` | The current client does **not** advertise this capability. It sends only `SourcePrefixes` and, unless `DisableIPv6` is set, `IPv6Overlay` (`shared/management/client/grpc.go:1098-1105`). Field 5 is therefore what you get. VERIFIED |
| `Version` (9) | Sync message version | — |

### 1.2 NetworkMap (`management.proto:448-492`)

| Field | Content | Notes |
|---|---|---|
| `Serial` | Monotonic. The client discards maps with a lower serial (`client/internal/engine.go:1640-1643`) | VERIFIED |
| `peerConfig` → `PeerConfig` (`:414-436`) | `address` (own overlay IPv4 **with prefix**, e.g. `100.92.17.5/16`), `address_v6` (16-byte IP + 1-byte prefix length), `dns` (deprecated), `fqdn`, `sshConfig`, `RoutingPeerDnsResolutionEnabled`, `LazyConnectionEnabled`, `mtu`, `autoUpdate{version, alwaysUpdate}` | The prefix on `address` is the account overlay network. Use it to derive the overlay CIDR. |
| `remotePeers[]` → `RemotePeerConfig` (`:547-568`) | `wgPubKey`, `allowedIps` (the peer's overlay /32 and, if enabled, its /128; routed prefixes are added later by the route manager), `fqdn`, `sshConfig`, `agentVersion`, `lazyState` (Default/Lazy/Eager) | Only peers that policy lets this peer talk to (either direction) are listed, plus the routing peers for its routes (INFERRED from `shared/management/types/networkmap_components.go:171-178`). |
| `remotePeersIsEmpty` | Distinguishes an empty list from an absent one. When set, the client removes all peers (`engine.go:1759-1766`) | VERIFIED |
| `offlinePeers[]` | Same shape. These peers are known to the account but login-expired or otherwise not connectable. They are shown in status only (`engine.go:1925-1935`). | VERIFIED |
| `Routes[]` → `Route` (`:657-668`) | `ID`, `Network` (CIDR string), `NetworkType` (0 invalid, 1 IPv4, 2 IPv6, 3 Domain — `route/route.go:40-47`), `Peer` (routing peer **WG pubkey**), `Metric`, `Masquerade`, `NetID` (human name; the HA group key is `NetID + "\|" + NetString`, `route/route.go:183-186`), `Domains[]` (punycode; wildcards such as `*.corp.example` allowed), `keepRoute`, `skipAutoApply` | For domain routes, `Network` is a **placeholder `192.0.2.0/32`** (`shared/management/types/networkmap_components.go:927-932`). It must never be treated as a real prefix. |
| `DNSConfig` (`:671-676`) | `ServiceEnable`, `NameServerGroups[]{NameServers[]{IP, NSType(1=UDP), Port}, Primary, Domains[], SearchDomainsEnabled}`, `CustomZones[]{Domain, Records[]{Name, Type, Class, TTL, RData}, SearchDomainDisabled, NonAuthoritative}`, `ForwarderPort` (deprecated, still read) | See §3. |
| `FirewallRules[]` (`:746-764`) | `Direction` IN/OUT, `Action` ACCEPT/DROP, `Protocol` (ALL/TCP/UDP/ICMP/CUSTOM, plus NETBIRD_SSH and NETBIRD_VNC markers), `PortInfo` (port or range), `PolicyID`, `customProtocol`, `sourcePrefixes` (packed 5- or 17-byte entries; supersede `PeerIP`) | Peer-to-peer ACLs **for this peer as receiver** (§5). |
| `firewallRulesIsEmpty` | If the rules are empty and this flag is not set, the server is legacy and the client allows all | VERIFIED (`client/internal/acl/manager.go:213-226`) |
| `routesFirewallRules[]` (`:807-837`) | `sourceRanges`, `action`, `destination`, `protocol`, `portInfo`, `isDynamic`, `domains`, `PolicyID`, `RouteID` | Only meaningful when **this** peer is a routing peer (forward-chain ACL). |
| `forwardingRules[]` (12) | Deprecated. The ingress port-forwarding feature was discontinued (`:484-485, 839-847`) | Ignore. |
| `sshAuth`, `vncAuth` | Hashed authorized user IDs for NetBird SSH and VNC servers | Not relevant unless the endpoint hosts SSH or VNC. |

### 1.3 What the client sends: `LoginRequest` / `SyncRequest` / `PeerSystemMeta`

Source: `management.proto:175-284`.
- `LoginRequest{setupKey, meta, jwtToken, peerKeys{sshPubKey, wgPubKey, authPubKey}, dnsLabels[]}`.
- `PeerSystemMeta` carries:
  - Machine and OS: `hostname`, `goOS`, `kernel`, `core`, `platform`, `OS`, `OSVersion`, `kernelVersion`
  - Versions: `netbirdVersion`, `uiVersion`
  - Hardware: `sysSerialNumber`, `sysProductName`, `sysManufacturer`, `sysHardwareUUID`
  - Environment and network: `networkAddresses[]{netIP, mac}`, `environment{cloud, platform}`
  - Posture data: `files[]{path, exist, processIsRunning}`, `certificateProofs[]`
  - `flags`: rosenpass, serverSSHAllowed, disableClientRoutes/ServerRoutes/DNS/Firewall, blockLANAccess, blockInbound, lazyConnectionEnabled, SSH sub-flags, disableIPv6, remoteJobsAllowed, serverVNCAllowed
  - `capabilities[]`, `syncMessageVersion`

The dashboard shows the flags, and management uses them as **policy inputs**. See §6 for what an embed build reports.

---

## 2. Routing semantics in the official client

### 2.1 Classification

`ClassifyRoutes` (`client/internal/routemanager/manager.go:677-701`, VERIFIED):
- A route whose `Peer == own pubkey` is a **server route**. This peer is the routing peer, and every route in the same HA group is excluded from client routes.
- All other routes are grouped by HA ID (`NetID|network-or-domains`) into a `route.HAMap`. Each HA group is one "network" with several candidate routing peers.

### 2.2 Choosing a routing peer within an HA group (VERIFIED)

Source: `client/internal/routemanager/client/client.go:157-217`.
- Candidates are ranked in this order:
  1. Connected beats not connected.
  2. Lower `Metric` wins.
  3. Direct (P2P) beats relayed.
  4. Lower latency wins.
- Latency switches need hysteresis: a gain of at least 20 ms, plus at least 20%, plus 4σ above noise. There is also a 30 s minimum dwell before switching (`client.go:32-72`).
- Only the chosen peer gets the prefix in its WireGuard AllowedIPs.

**DOCS** (https://docs.netbird.io/manage/networks): the lowest metric is primary. With equal metrics the client picks by connection type, then latency. This is failover, not load balancing.

### 2.3 Static (network) routes

- The handler is static (`client.go:1171-1180`). It adds the prefix to the system route table through a refcounter, and to the chosen peer's WireGuard AllowedIPs.
- In **netstack/userspace mode** (which embed uses), system routes are a **no-op** (`manager.go:151, 181-190`). AllowedIPs are still programmed (`manager.go:192-211`).
- So inside sing-box, the *embedder* must steer traffic into the NetBird netstack. NetBird will not.
- When the device has no v6 overlay address, v6 prefixes are ignored for AllowedIPs (`manager.go:194-199`).

**Overlapping prefixes** (INFERRED from the refcounters):
- Within one peer's AllowedIPs, WireGuard does longest-prefix match. In the OS, the system table does longest-prefix match.
- The *same* prefix under two different NetIDs is refcounted. The first HA group to add it owns the AllowedIP entry (`refcounter.NewAllowedIPs`). There is no cross-NetID metric arbitration.
- For a router: use longest-prefix match across all selected routes; on an exact tie, any member is fine.

### 2.4 Domain (DNS) routes and Network domain resources

Two handler implementations exist, chosen by `PeerConfig.RoutingPeerDnsResolutionEnabled` (the account setting "DNS resolution on routing peers") — `engine.go:1698-1712, 1797-1802`; `client.go:1171-1180`.

**DNS interceptor (flag true; the current default path)** — `client/internal/routemanager/dnsinterceptor/handler.go`:
- The route's domains are registered in the local NetBird DNS server at priority **100** (`PriorityDNSRoute`). That beats custom zones (75), match-domain nameservers (50), the primary nameserver (1) and fallback (−100) (`client/internal/dns/handler_chain.go:21-26`; `handler.go:79-81`).
- Each query for a matching name, *of any type*, is forwarded to the **chosen routing peer's overlay IP** on the forwarder port (`handler.go:229-265`). Falling through to the system resolver would risk an NXDOMAIN that poisons the name.
  - The forwarder port is `ForwarderPort` from `DNSConfig`: 5353 (`ForwarderClientPort`), or 22054 when every peer in the account is ≥ the required version (`dns/dns.go:22-25`; `management/internals/controllers/network_map/controller/controller.go:730-770`).
  - DOCS (https://docs.netbird.io/manage/dns): the port changed 5353 → 22054 in v0.59.0, and 5353 is used if any peer is older.
  - If no routing peer is chosen, the client answers SERVFAIL.
- Every A/AAAA in the answer becomes a host prefix (/32 or /128). Each prefix is added to system routes and to the chosen peer's AllowedIPs *before* the reply is written. On iOS a settle delay is added (`handler.go:312-363, 389-455`).
- **TTL is not used.** Prefixes are diffed per resolved name on each new answer:
  - If `keepRoute == false`, old IPs are removed when a new answer omits them.
  - If `keepRoute == true`, IPs accumulate until the route is removed.
- Network-resource domain routes always have `KeepRoute: true` (`shared/management/types/networkmap_components.go:912`; `management/server/networks/resources/types/resource.go:133`).
- On Android only, a fake-IP mode rewrites answers (`handler.go:400-411, 521-552`). This does not apply to Apple.

**Legacy dynamic route (flag false)** — `client/internal/routemanager/dynamic/route.go:26-29`:
- The client resolves the domains itself through its own resolver every `DefaultInterval = 1 min` (2 s minimum, 5 s on failure).
- The resolved IPs are installed as above.

### 2.5 Exit nodes (0.0.0.0/0, and ::/0 paired as `<NetID>-v6`)

Selection logic (VERIFIED, `manager.go:737-862`):
- At most **one** exit node is selected.
- A persisted user choice wins first.
- Otherwise the client takes whatever management marks `skipAutoApply == false`. If several are marked, the lexicographically smallest NetID wins.
- Otherwise none is selected. An exit node the map does not auto-apply stays off until the user picks it.
- A user "deselect all" is never overridden.
- The v6 exit route follows its v4 base (`manager.go:764-780`).

Product view:
- **DOCS** (exit-node docs, https://docs.netbird.io/manage/network-routes/use-cases/by-scenario/exit-nodes): "Auto Apply" is on by default and requires client ≥0.55.0. The user's selection always wins.
- **DOCS** (https://docs.netbird.io/manage/networks): Networks have replaced Routes for everything except exit nodes. Networks enforce ACLs by default; a legacy route without ACL groups is unrestricted.

### 2.6 DisableClientRoutes / DisableServerRoutes / BlockInbound

- `DisableClientRoutes` (VERIFIED):
  - The route manager skips all client-route processing: no selection, no handlers, no DNS-route interception, no AllowedIPs for routed prefixes (`manager.go:151, 244, 452-473`).
  - It still records `clientRoutes` for status.
  - `CurrentRouteRange` returns only the overlay network(s) (`manager.go:493-504`).
- `DisableServerRoutes`: this peer won't act as a routing peer.
- `BlockInbound` forces `DisableServerRoutes` (`client/internal/connect.go:737`).

### 2.7 Rules for the "belongs to NetBird" set (for a sing-box router)

1. **Overlay:** the v4 overlay prefix taken from `PeerConfig.address` (e.g. `100.x.0.0/16`), and the v6 overlay from `address_v6`, if present. This matches the official `overlayNetworks()` (`manager.go:870-884`).
   - A finer option is the union of `RemotePeerConfig.allowedIps` overlay host addresses. Traffic to overlay IPs of peers not in the map is dropped by WireGuard anyway.
2. **Static routes:** for each *selected* HA group whose route type is IPv4 or IPv6 (not Domain), add `Network`. Exclude:
   - groups this peer serves itself;
   - exit-node groups that are not selected (`FilterSelectedExitNodes`);
   - everything, when DisableClientRoutes is on.

   0.0.0.0/0 and ::/0 belong only when that exit node is selected. Prefer making exit-node use an explicit sing-box route rule rather than implicit.
3. **Domain routes:** match by domain suffix, including wildcards, against `Route.Domains`. The real IP membership is **dynamic**: add an IP when NetBird's resolver returns it for a routed domain, and keep it per `keepRoute`. Never add `192.0.2.0/32`.
   - In sing-box terms, either route by sniffed or resolved domain to the NetBird outbound, or, better, let NetBird's DNS interceptor do the resolution and observe its answers. The other research covers whether embed exposes that.
4. **The NetBird DNS listener IP** (§3.4) must be reachable through the NetBird endpoint.
5. **Longest-prefix match** between NetBird prefixes and other outbounds (Tailscale, LAN). A NetBird /16 inside 100.64/10 beats a Tailscale /10 route; per-host Tailscale /32s beat a NetBird /16. See §4.

---

## 3. DNS semantics in the official client

### 3.1 Inputs

`DNSConfig` → `nbdns.Config` (`engine.go:1858-1920`, VERIFIED).

`ServiceEnable=false` means the peer is in a "DNS management disabled" group. Management then sends **no zones and no nameserver groups** (`shared/management/types/networkmap_components.go:180-199`). The client stops its DNS service unless it is in permanent (mobile) mode (`client/internal/dns/server.go:682-692`).

### 3.2 Handler chain

Highest priority first (`client/internal/dns/handler_chain.go:21-26`):

| Priority | Handler | Behavior |
|---|---|---|
| 150 | Management-domain cache | Resolves NetBird's own management, signal and relay hostnames from a cache. This avoids a bootstrap loop when a primary nameserver is reached via the tunnel. |
| 100 | DNS routes (interceptor) | §2.4. Forwarded to the routing peer's forwarder. |
| 75 | Local custom zones | **Peer zone** (e.g. `netbird.cloud`, `netbird.selfhosted`, or the account's custom `DNSDomain`) is authoritative: unknown names get NXDOMAIN. **User custom zones** are `NonAuthoritative`: an NXDOMAIN falls through to the next handler, signalled internally by the `Zero` header bit (`client/internal/dns/local/local.go:230-245`). A lone zone from an old server is treated as authoritative (`engine.go:1875-1884`). |
| 50 | Match-domain nameserver groups | Per-domain upstream. A domain matches its subdomains. Groups with the same domain are merged and raced (`server.go:911-990, 1414-1440`). |
| 1 | Primary nameserver group(s) | Root zone `.` (`server.go:933-937, 1418-1421`). |
| −100 | Fallback | The host's original nameservers, captured before NetBird took over (`server.go:825-869`). The official **iOS** client hard-codes Quad9 → Cloudflare → Google, v4 and v6 (`client/internal/dns/host_ios.go:20-31`). |

**Peer zone records** (VERIFIED, `shared/management/networkmap/peers_custom_zone.go:16-100`):
- A record for `label.<dnsDomain>` → overlay v4, TTL **300**.
- AAAA only if the peer has v6, supports it, and is in an IPv6-enabled group.
- Extra DNS labels get the same records.

**Reverse zones:** when any custom zone exists, the client synthesizes PTR zones for the v4 and v6 overlay networks (`engine.go:1914-1919`; `client/internal/dns.go:15-140`).

Account DNS domain: the self-hosted default is `netbird.selfhosted` (`management/internals/server/server.go:39`); Cloud uses `netbird.cloud`. Admins can set `Settings.DNSDomain` (`management/server/types/settings.go:44-45`).

### 3.3 Host integration: search domains and "route all"

`dnsConfigToHostDNSConfig` (`client/internal/dns/host.go:97-127`, VERIFIED):
- `RouteAll = true` iff any nameserver group with servers is Primary. The OS then sends **all** DNS to NetBird.
- Match-domain nameserver domains become host domains, with `MatchOnly = !SearchDomainsEnabled`.
- Custom zones (including the peer zone) become host domains, with `MatchOnly = SearchDomainDisabled`. **By default the peer zone is a search domain**, so `myhost` resolves to `myhost.netbird.cloud`.
- The search-domain list is every non-MatchOnly domain (`server.go:644-656`).

DOCS (https://docs.netbird.io/manage/dns):
- Match domains work only on macOS, Windows 10+, and systemd-resolved Linux. NetBird recommends always assigning a primary nameserver.
- With no nameservers on macOS/Windows/mobile, NetBird doesn't touch DNS, so peer names don't resolve.

### 3.4 Local resolver address

- **Userspace/netstack (embed):** `ServiceViaMemory` answers at the **second-to-last IP of the overlay network**, port 53 (`client/internal/dns/service_memory.go:29-39`; `server.go:230-234`). For a /16 that is `100.x.255.254`; DOCS confirms "100.x.255.254:53". Packets to that IP on the WireGuard device are intercepted in-process.
- **Kernel mode:** listens on the overlay IP, 127.0.0.1 or 127.0.0.153, port 53, falling back to 5053 or a random port plus DNAT (`client/internal/dns/service_listener.go:264-300`). It is IPv4-only.

### 3.5 Answer vs forward: requirements for a re-implementation that matches the official client

| Query | Official behavior | Re-implementation must |
|---|---|---|
| Name under a DNS-route domain (route selected, client routes enabled) | Forward **all qtypes** to the chosen routing peer's `overlayIP:ForwarderPort` over the tunnel. Install the returned A/AAAA as routed /32 or /128 *before* replying. SERVFAIL if there is no routing peer. | Do the same. Routing the resolved IPs through NetBird is mandatory, or the domain resource is unreachable. |
| Name in the peer zone (authoritative) | Answer A/AAAA from records; NXDOMAIN for unknown names. Also answer the overlay PTR. | Answer locally; never leak to the system resolver (privacy and correctness). |
| Name in a user custom zone (non-authoritative) | Answer if a record exists, otherwise fall through to match-domain, primary, then fallback. | Same. |
| Name under a match-domain nameserver group | Forward to that group's nameservers (UDP), routed through NetBird if their IPs fall in NetBird routes. | Forward, and route the upstream IPs per §2.7. |
| Any other name, primary NS present | Forward to the primary nameserver (company resolver). | **Policy decision.** Official behavior sends *all* DNS to the company resolver. An IT team may rely on this for filtering and logging. |
| Any other name, no primary | Fallback (host resolvers; public resolvers on iOS). | Leave to sing-box's normal DNS. |
| Short name, search domain | The OS appends search domains. | sing-box has no OS search-list semantics. Emulate by expanding single-label queries against the search list, or document it as unsupported. |

---

## 4. Network range

**Default range** (VERIFIED, `management/server/types/network.go:19-58`):
- Each account gets a **random /16 out of 100.64.0.0/10** (64 possible /16s).
- It also gets a random ULA **/64** for IPv6 (`fd` + random 40-bit Global ID + 16-bit subnet). The proto comment's example is `fd00:4e42::/64` (`management.proto:1037-1038`).

**Admin-changeable** (VERIFIED, `management/server/account.go:362-420, 2578-2620`):
- `Settings.NetworkRange` can be changed. A change **re-allocates every peer IP**.
- Validation rejects loopback, multicast and link-local ranges, requires a minimum size, and checks capacity (`management/server/http/handlers/accounts/accounts_handler.go:63-140`).
- Ranges outside 100.64/10 are allowed (for example RFC 1918).
- `NetworkRangeV6` is separately settable.

**IPv6 overlay** (VERIFIED):
- Opt-in per group through `IPv6EnabledGroups`; an empty list means disabled (`management/server/types/settings.go:70-74`).
- It needs the client capability `IPv6Overlay`, and the client can opt out with `DisableIPv6`.

**Collision with Tailscale:**
- Tailscale assigns from the whole 100.64.0.0/10. Its reserved addresses include 100.100.100.100 (MagicDNS) and 100.100.0.0/24, 100.115.92.0/23 (DOCS, https://tailscale.com/kb/1304/ip-pool).
- A NetBird /16 therefore always lies inside Tailscale's space. Individual Tailscale node IPs can land inside the NetBird /16 (probability about 1/64 per node).
- Mitigations:
  1. Longest-prefix routing with per-host Tailscale /32s from its netmap, plus the NetBird /16. Collisions are still ambiguous for hosts present in both.
  2. A Tailscale IP pool (`nodeAttrs` → `ipPool`, beta) that excludes the NetBird /16.
  3. Ask the NetBird admin to move `NetworkRange` outside 100.64/10. This is disruptive: every peer is renumbered.
  4. Detect the overlap at runtime and surface a warning.
- 100.100.100.100 can never be a NetBird peer IP in practice. INFERRED: the random /16 could be 100.100.0.0/16, in which case the NetBird DNS IP is 100.100.255.254, which still does not collide.

**Headscale** default prefixes are `100.64.0.0/10` and `fd7a:115c:a1e0::/48` (INFERRED from the example config). Set `prefixes.v4` to a non-overlapping /16 to make collision tests deterministic.

---

## 5. Access control, BlockInbound / BlockLANAccess, lazy connections

**Policies:**
- Policies (source groups → destination groups/resources, protocol, ports, bidirectional flag, source posture checks) are compiled by management into:
  - (a) **peer visibility**: who appears in `remotePeers`;
  - (b) `FirewallRules` for the **receiving** peer.
- The client installs IN rules as filter rules keyed by source prefixes. OUT rules are skipped on stateful firewalls (`client/internal/acl/manager.go:344-385`). Enforcement is **ingress-side, on the destination peer**; replies are allowed statefully.
- Network-resource access is enforced on the **routing peer's forward chain** via `routesFirewallRules`. DOCS (https://docs.netbird.io/manage/networks): reaching the routing peer itself needs a separate peer policy.

**BlockInbound** (VERIFIED):
- The ACL manager is not created (`client/internal/engine.go:712-714`), so the firewall stays default-deny for inbound tunnel traffic.
- It also forces `DisableServerRoutes` (`client/internal/connect.go:737`; `engine.go:2708`).
- It is reported in `Flags.blockInbound`.
- A client-only peer with BlockInbound **still fully works as a source**: outbound connections and their stateful replies are fine. It only fails policies where it is a *destination*: someone SSHing or pinging into it, or acting as a routing peer or exit node.
- For a phone or laptop app this is the safest default and is visible to admins. INFERRED: typical "employees → servers" policies are satisfied.

**BlockLANAccess** (VERIFIED, `engine.go:798-850`):
- Only matters when this peer is a **routing peer**. It adds DROP rules for routed traffic towards the host's own local interface prefixes, so the peer can't be a stepping stone into the LAN.
- It is a no-op if BlockInbound is set. It is reported in Flags.

**DisableFirewall:** no firewall manager, so inbound is not filtered. Avoid this; IT teams would object.

**Lazy connections** (DOCS, https://docs.netbird.io/manage/peers/lazy-connection; VERIFIED, `client/internal/lazyconn/*`):
- WireGuard/ICE connections are opened on demand: on outbound traffic, a remote signal, or a DNS warm-up for custom-zone answers. They close after 15 min of inactivity (`NB_LAZY_CONN_INACTIVITY_THRESHOLD`, minimum 1 min; `client/internal/lazyconn/inactivity/manager.go:15-18`).
- Routing peers, and HA groups while any member is active, stay connected.
- Precedence: account flag (`PeerConfig.LazyConnectionEnabled`) < per-peer `lazyState` from management < local `NB_LAZY_CONN` / MDM < embed `Options.LazyConnectionEnabled` (`client/embed/embed.go:96-103`).
- **Pros:** far fewer ICE/keepalive sessions, so less memory, CPU, wakeups and battery. This matters inside a 50 MB iOS NetworkExtension when an account has hundreds of peers.
- **Cons:** the first-packet latency of ICE setup (the packet is no longer dropped since v0.74.0); dependence on Signal availability; churn if only one side is lazy.
- Remote peers decide lazy support from **our reported version**: `IsSupported` accepts the "development" prefix and versions ≥0.45.0, and rejects strings without a dot (`client/internal/lazyconn/support.go:12-31`). The docs require ≥0.50.1.

---

## 6. Auth and lifecycle

**Setup keys** (VERIFIED, `management/server/types/setupkey.go:33-58`):
- Fields: `Type` (one-off or reusable), `ExpiresAt`, `Revoked`, `UsageLimit`, `AutoGroups` (groups the new peer joins), `Ephemeral`, `AllowExtraDNSLabels`.
- Ephemeral peers are deleted after **10 min** offline (`management/internals/modules/peers/ephemeral/interface.go:11`).
- Setup-key peers **are not subject to login expiration** (`management/server/peer/peer.go:516-530`). DOCS recommends them for headless peers.

**SSO (JWT) peers:**
- These are user-linked: `UserID` is set and the user's auto-groups apply.
- **Login expiration:** account default 24 h (`management/server/types/account.go:35`), configurable, and switchable per peer.
- On expiry, `Sync` and `Login` return a `PeerLoginExpired` error (`management/server/peer.go:1195-1210, 1636-1648`). The peer appears in others' `offlinePeers`, and the client must run PKCE or device flow again.
- `ExtendAuthSession` refreshes the deadline with a fresh JWT. `sessionExpiresAt` lets the UI warn in advance.
- A blocked owner user also blocks sync.
- A separate **inactivity expiration** disconnects idle SSO peers (`management/server/account.go:849-905`).

**Peer approval:**
- DOCS (https://docs.netbird.io/manage/peers/approve-peers): Cloud Business plan, or self-hosted with an Enterprise commercial license; not in the Community Edition.
- A pending peer reaches management but gets no network access. VERIFIED: `RequiresApproval` gates the network map (`management/server/peer.go:1347-1352`).
- An EDR integration (CrowdStrike) can auto-approve.

**Posture checks** (VERIFIED, `management/server/posture/checks.go:16-23`; evaluated in `shared/management/networkmap/nmdata/posture*.go`):
- They are attached to policies as *source* checks. A failing peer is dropped from that policy's sources, and a check error counts as a fail (`nmdata/posture.go:30-46`).
- They are re-evaluated when reported meta changes (management ≥0.74.0; DOCS https://docs.netbird.io/manage/access-control/posture-checks).

| Check | Self-reported input | What an embed-based client in sing-box reports (INFERRED unless noted) |
|---|---|---|
| NBVersionCheck | `netbirdVersion` | The `version.version` ldflag of the netbird module. In an unflagged build this is the literal **`development`**. `development` **fails** NBVersionCheck because `NewVersion` errors (`nmdata/posture_nb_version.go:19-23`), but it is treated as "newest" for feature gating, such as forwarder port 22054 and skipping deprecated fields (`management/internals/controllers/network_map/controller/controller.go:754-760`; `management/internals/shared/grpc/conversion.go:252-255`). VERIFIED |
| OSVersionCheck | `goOS` + `OSVersion` (darwin/ios/android) or `kernelVersion` (linux/windows) | On iOS, `client/system/info_ios.go:20-44` takes OS name and version from the ctx keys `OsNameCtxKey` / `OsVersionCtxKey`. If unset they report the literal `"sysName"` / `"swVersion"` → **fails**. The embedder must supply the real UIDevice values; that is honest reporting. macOS uses real sysctl values. |
| GeoLocationCheck | None from the client: server GeoIP of the connection source IP | Real egress location. Note that sing-box may send management traffic through a proxy outbound, which changes the apparent geo and public IP. |
| PeerNetworkRangeCheck | `networkAddresses` (local NIC prefixes) + server-observed public IP | On iOS this is the NIC list from `net.Interfaces()` without MACs. Inside a NetworkExtension these may include sing-box's own utun. |
| ProcessCheck | `files[]` existence and running state for paths in `Checks.Files` | On iOS `checkFileAndProcess` returns empty (`info_ios.go:101-104`) → fails. Same as the official iOS app. |
| CertificateCheck | `certificateProofs` (signed nonce with a keychain certificate) | Desktop and server only; mobile always fails (DOCS). Embed on macOS: depends on keychain access from the extension sandbox. Unknown. |

**`uiVersion`** is taken from the outgoing gRPC `user-agent` only if it starts with `netbird` (`client/system/info.go:158-171`). Otherwise it is empty.

**Policy constraint (do not spoof):**
- Leave `uiVersion` empty, or populate it only through a path that does not claim "netbird".
- Never hand-set `netbirdVersion` to an official release string to pass an NBVersionCheck.
- An **honest, defensible** option is to stamp the *actual vendored netbird module version*, e.g. `0.84.1`, via `-X github.com/netbirdio/netbird/version.version=<go.mod version>`. The protocol code really is that version, and management gates features on it.
  - It would be good to add a distinguishing suffix that NetBird's sanitizer strips, e.g. `0.84.1-singbox.<rev>`. `sanitizeVersion` keeps only the part before `-` (`version/compare.go:9-13`), so posture and feature gates still work while admins can tell the peer apart.
  - This must be agreed with the user/IT. The default (`development`) is also honest but fails NBVersionCheck.
- Set `hostname`/DeviceName to something self-identifying, e.g. `<user>-iphone-singbox`.

---

## 7. Self-hosting and throwaway test environments

**Current architecture** (VERIFIED, `combined/config.yaml.example:1-60`; `infrastructure_files/getting-started.sh`):
- A single **`netbirdio/netbird-server`** container (the "combined" server) runs **management + signal + relay + STUN**. gRPC, HTTP API, Signal and Relay (WebSocket/QUIC) all share **:443**; STUN is on **UDP 3478**.
- **Embedded IdP (Dex)** is served at `/oauth2`, with a CLI redirect at `http://localhost:53000/`. External IdPs can be added.
- Supporting containers: `dashboard` and `traefik` (Let's Encrypt), plus an optional `proxy` (reverse-proxy "expose" feature) and CrowdSec.
- Store: SQLite with an encryption key.
- The older multi-container layout (separate management/signal/relay/coturn + Zitadel) still exists in `getting-started-with-zitadel.sh` and `getting-started-with-dex.sh` but is legacy.
- The combined server is AGPLv3 (`combined/LICENSE`).

**Quickstart** (DOCS, https://docs.netbird.io/selfhosted/selfhosted-quickstart):
```
curl -fsSL https://github.com/netbirdio/netbird/releases/latest/download/getting-started.sh | bash
```
- Choose `[0]` for the built-in Traefik.
- Requirements: a Linux VM with 1 vCPU / 2 GB; public TCP 443 and UDP 3478; TCP 80 free; a public domain; Docker Compose, `jq`, `curl`.
- Create the first admin at `https://<domain>/setup`.
- The script also accepts `use-ip`, which installs over plain HTTP on the host IP without TLS (`getting-started.sh:131-139, 568-569`). That suits a LAN-only throwaway, but iOS ATS and gRPC-over-HTTP from a NetworkExtension may need exceptions; a real domain plus LE is less friction.

**Test flow:**
1. Create a setup key (reusable or ephemeral, with an auto-group).
2. Add a Linux peer as a routing peer and exit node.
3. Add a Network with an IP resource and a domain resource (exercises the 22054 forwarder).
4. Add a custom zone and a match-domain nameserver, then a primary nameserver.
5. Toggle lazy connections, an NBVersion posture check, and BlockInbound expectations.

**Tailscale side:**
- Headscale in Docker (DOCS, https://headscale.net/stable/setup/install/container/): `headscale/headscale:<ver>` with `config.yaml` (set `server_url`, TLS, and `prefixes.v4` to a /16 that deliberately overlaps or avoids the NetBird /16), ports 8080/9090.
- Then `headscale users create t` and `headscale preauthkeys create --user t --reusable --ephemeral`.
- Alternatively, use a free Tailscale personal tailnet with an `ipPool` to force a range.

---

## 8. Licensing

**NetBird** (VERIFIED, `LICENSE:1-2`; `LICENSES/REUSE.toml`):
- **BSD-3-Clause** everywhere except `management/`, `signal/`, `relay/` and `combined/`, which are **AGPL-3.0-only**.
- `go list -deps ./client/embed` (darwin) pulls only `client/`, `shared/` (including `shared/relay/client` and `shared/signal/client`, which are BSD), `dns/`, `route/`, `util/`, `version/`, `flow/`, `encryption/`, `formatter/`, `monotime/` and `upload-server/`. It pulls **no AGPL directories**.
- BSD-3 obligations:
  - Keep the copyright notice and disclaimer in binary documentation (an acknowledgements screen).
  - Don't use "NetBird GmbH" or the contributors' names to endorse or promote. Clause 3, plus trademark: don't call the product "NetBird".
- Re-check the AGPL boundary if the build tags for iOS differ (INFERRED low risk).

**sing-box** (VERIFIED, `sing-box checkout/LICENSE`):
- GPLv3-or-later, plus an additional term: *"no derivative work may use the name or imply association with this application without prior consent."*
- This is a GPLv3 §7(c)/(e)-style naming restriction. A personal fork must be renamed (not "sing-box", not "SFI"/"SFM") and must not imply official association unless consent is obtained.
- The current fork's app name and bundle ID should be checked against this.

**Combined binary:**
- BSD-3 code is GPL-compatible, so the combination is distributed under **GPLv3**.
- Every recipient, including TestFlight testers, must be offered the Corresponding Source of the exact build, including the NetBird module version and patches.
- The App Store / TestFlight terms conflict with GPLv3 §10 (no further restrictions); this is the well-known VLC precedent.
  - For a *personal/internal* TestFlight to a small group of testers who also get the source, the practical risk is low.
  - Distributing through the public App Store a fork of someone else's GPL code needs the copyright holder's acquiescence. sing-box upstream itself ships SFI on the App Store; a fork does not inherit that permission.
- Also attribute WireGuard-go (MIT), gVisor (Apache-2.0), pion (MIT) and so on.

---

## Implications for the design

1. **The route set is three-part:**
   - overlay prefix(es) from `PeerConfig`;
   - selected static routes (minus own server routes, minus unselected exit nodes);
   - a **dynamic** domain-route IP set fed by NetBird's DNS interceptor.

   Domain-route `Network` (`192.0.2.0/32`) must be ignored. Expose NetBird's chosen exit node as an explicit, user-visible toggle.
2. **DNS must go through NetBird's resolver for NetBird names.** Use match rules in sing-box DNS for:
   - the peer zone,
   - custom zones,
   - match-domain nameserver domains,
   - DNS-route domains,
   - the overlay reverse zones.

   Send these to NetBird's in-netstack resolver at `lastIP-1:53` of the overlay. Its replies are what program AllowedIPs for domain resources.

   Whether to honor a **primary** nameserver (route-all) should be a visible setting: on by default to match the official client and IT expectations, overridable.
3. **Run in netstack mode** (system routes are a no-op there) with `BlockInbound=true` by default. That gives a client-only peer that IT can see in the dashboard. Do not offer `DisableFirewall`. Routing-peer or exit-node roles are out of scope.
4. **Collision handling with Tailscale:** compute both overlays and warn when they overlap. Rely on longest-prefix match (NetBird /16 vs Tailscale per-host /32 and /10). Document the `ipPool` and `NetworkRange` remedies.
5. **Lazy connections:** follow management by default. Rely on embed's DNS warm-up. Since memory matters in the extension, consider forcing lazy on for large accounts, but never force eager.
6. **Identity and honesty:**
   - Report real OS name and version (iOS ctx keys).
   - Report a real version: the vendored module version with a `-<fork>` suffix, or `development`. Decide with IT, and document that `development` fails NBVersion posture checks.
   - Leave `uiVersion` empty, and use a self-identifying hostname.
   - Never claim `netbird-*` UI agents.
7. **Auth:** support setup keys (headless and test) and SSO via PKCE or device flow. Handle `PeerLoginExpired` by surfacing a re-login prompt, and use `sessionExpiresAt` for advance warnings and `ExtendAuthSession`.
8. **Licensing:** rename the fork, ship GPLv3 source for every TestFlight build, and include the NetBird BSD-3 notice. The final product must not be named or branded "NetBird" or "sing-box".

## Open questions

- Does embed expose (a) the selected and active client routes, (b) the current DNS-route-resolved IPs, and (c) a way to send DNS queries into its in-memory resolver from outside the netstack? This is for the embed-internals research.
- Can the embed client set `OsNameCtxKey` / `OsVersionCtxKey` (and DeviceName) through `embed.Options`, or does that need a fork-local patch?
- Version string policy: is `0.84.1-<fork>` acceptable to the IT team as "not spoofing"? Would they rather exempt the device from NBVersionCheck via a separate policy?
- Will the company account have `RoutingPeerDnsResolutionEnabled` on? If off, the legacy 1-minute local resolution path is used, and DNS-route IPs come from local resolution rather than the routing peer.
- Search-domain emulation: is single-label expansion needed in sing-box DNS, or acceptable to omit?
- CertificateCheck on macOS from a NetworkExtension: is keychain access feasible?
- Peer approval / Enterprise features on the company's deployment: Cloud or self-hosted, and which plan?
- GPLv3 versus TestFlight distribution scope: is it personal only, or wider in the company? Has the sing-box author's consent been obtained for any distribution beyond personal use?
- The local checkout's newest tag is v0.84.0-rc.1. Confirm that v0.84.1 has no proto changes against `c6e0765ad` before pinning.
