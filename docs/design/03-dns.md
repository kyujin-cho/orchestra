# 03 — NetBird DNS Transport Design

Summary: This document designs the sing-box `netbird` DNS server type (`protocol/netbird/dns_transport.go`). Following [ADR 0003](adr/0003-dns-forward-not-reimplement.md), it forwards NetBird-scoped DNS queries to NetBird's own in-memory resolver (`<lastIP>:53`) with UDP-to-TCP truncation fallback, captures dynamically resolved IPs for NetBird domain routes, and specifies **Decision D6** (primary nameserver / route-all DNS policy) and DNS leak analysis.

Status: Draft (2026-12-07)

## 1. Model and registration

Model the transport on `sing-box: protocol/openconnect/dns_transport.go` (397 LOC) rather than `protocol/tailscale/dns_transport.go` (627 LOC), because Tailscale's transport relies on fork-only tsnet hooks (`SetOnReconfigListener`, `ExportMagicDNSHosts`) whereas OpenConnect shows the clean pushed-split-DNS binding pattern (`research/01 §5.2`, verified in `sing-box: protocol/openconnect/dns_transport.go:27-117`).

- Constant: `C.DNSTypeNetBird = "netbird"` in `constant/dns.go`.
- Options (`option/netbird.go`):

```go
type NetBirdDNSServerOptions struct {
    Endpoint               string `json:"endpoint,omitempty"`
    AcceptDefaultResolvers bool   `json:"accept_default_resolvers,omitempty"` // Decision D6; default false
    AcceptSearchDomain     bool   `json:"accept_search_domain,omitempty"`     // default false
}
```

- Interfaces implemented (`research/01 §5.1`):
  - `adapter.DNSTransport` (embedding `dns.TransportAdapter`)
  - `adapter.DNSTransportWithPreferredDomain` (`PreferredDomain(domain string) bool`): required for DNS rule `"preferred_by": ["nb-dns"]` (`research/01 §4.1`).
  - `adapter.DNSTransportWithConfiguration` (`ServerAddresses()`, `SearchDomains()`): exposes NetBird search domains when `accept_search_domain=true`.
  - `adapter.Referrer` (`References() ([]string, []string)`) returning the bound endpoint tag.
- Binding constraint: at `StartStateInitialize`, look up `options.Endpoint` via `endpointManager.Get`, type-assert `*Endpoint`, and claim the single `endpoint.dnsTransport` slot (at most one `netbird` DNS server per `netbird` endpoint, mirroring `protocol/openconnect/dns_transport.go:96-109`).

## 2. Query forwarding flow

```mermaid
flowchart TD
    Q["App DNS Query (from TUN hijack-dns)"] --> R0["DNS Rule 0: inbound in [ts, nb, wg]?"]
    R0 -->|Yes| Reject["REJECT (isolation invariant)"]
    R0 -->|No| R1["DNS Rule 1: preferred_by [nb-dns]?"]
    R1 -->|No| R2["Next rules: preferred_by [ts-dns] -> final (local)"]
    R1 -->|Yes| Ready{"nb endpoint started &\nDNSConfig.ServiceEnable?"}
    Ready -->|No| Fail["Return SERVFAIL / error"]
    Ready -->|Yes| UDP["Forward UDP via\nclient.DialContext('udp', '<lastIP>:53')"]
    UDP --> Trunc{"Response TC=1\n(truncated)?"}
    Trunc -->|Yes| TCP["Retry TCP via\nclient.DialContext('tcp', '<lastIP>:53')"]
    Trunc -->|No| Inspect["Is QNAME a NetBird\ndomain-route domain?"]
    TCP --> Inspect
    Inspect -->|Yes| Capture["Extract A/AAAA answers ->\nupdate endpoint dynamicDomainIPs\n(respect keepRoute)"]
    Inspect -->|No| Return["Return dns.Msg to caller"]
    Capture --> Return
```

### 2.1 Target address (`<lastIP>:53`)

In userspace/netstack mode, NetBird's `ServiceViaMemory` listens on `nbnet.GetLastIPFromNetwork(overlayNetwork, 1)` (broadcast minus 1, e.g., `100.x.255.254` for a `/16`) port `53` (`netbird: client/internal/dns/service_memory.go:29-41`, `research/SYNTHESIS §3`).

- `nb-dns` obtains the exact `netip.AddrPort` from `endpoint.DNSAddress()` (Patch 5) or computes `broadcast - 1` from `PeerConfig.Address`.
- Transport dials through `endpoint.DialContext(ctx, "udp", addrPort)` (never through the host OS or sing-box router, so there is no routing loop and no DNS leak).
- **TCP fallback**: if the UDP response sets `msg.Truncated == true` (`TC=1`) or UDP fails with message-too-large, retry the identical query over `endpoint.DialContext(ctx, "tcp", addrPort)` with a 2-byte length prefix (`miekg/dns` TCP framing). NetBird's `ServiceViaMemory` lazily starts its in-memory TCP DNS server on the first TCP packet to `<lastIP>:53` (`research/02 §4.1`, `netbird: client/internal/dns/service_memory.go:101-162`).
- **Upstream NS groups inside the overlay/routed networks**: NetBird's `upstream_ios.go` and `upstream_general.go` must have Patch 1 applied so queries forwarded by NetBird's own handler chain to a private company DNS server dial via `ExchangeWithNetstack` rather than failing on a missing utun or leaking onto the host interface (`01-netbird-fork.md`, `research/02 §4.1`).
- **Design 2 note**: if Design 2 is later enabled (`GetNet() == nil`), `nb-dns` calls the fork's in-process `ExchangeDNS(ctx, msg)` hook (invoking NetBird's `HandlerChain`) instead of dialing via gVisor netstack (`01-netbird-fork.md`).

## 3. Preferred-domain set (`PreferredDomain`)

`PreferredDomain(domain string) bool` is evaluated by sing-box's DNS rule item `{"preferred_by": ["nb-dns"], "server": "nb-dns"}` (`research/01 §4.1`). The domain set is rebuilt atomically on every `NetworkMap` update (`02-endpoint.md §6.2`):

| Source in `NetworkMap` | Matching rule | Included when |
|---|---|---|
| Authoritative peer zone (`CustomZones` peer zone, e.g., `netbird.cloud`, `netbird.selfhosted`, or custom `DNSDomain`) | Suffix match (zone and all subdomains) | `DNSConfig.ServiceEnable == true` |
| User custom zones (`CustomZones[]`) | Suffix match | `DNSConfig.ServiceEnable == true` |
| Match-domain nameserver groups (`NameServerGroups[]` with `Primary == false`) | Suffix match on each entry in `Domains[]` (matches domain and subdomains, `research/05 §3.2`) | `DNSConfig.ServiceEnable == true` and `len(NameServers) > 0` |
| Domain routes (`Routes[]` with `NetworkType == 3`, `Domains[]`) | Exact match for non-wildcard entries; strict subdomain suffix match for `*.example.com` entries (`netbird: client/internal/dns/handler_chain.go:337-353`) | `!disable_client_routes` and route is selected |
| Overlay reverse PTR zones (`*.in-addr.arpa`, `*.ip6.arpa` for overlay prefixes) | Suffix match | `DNSConfig.ServiceEnable == true` and any custom zone exists (`research/05 §3.2`) |
| Root `.` (all other domains) | Catch-all | **Only** if a Primary `NameServerGroup` exists **and** `accept_default_resolvers == true` (**Decision D6**) |

**Important netstack caveat (verified in source):** NetBird's netstack host manager is a no-op and registers **no root fallback handler** (`research/02 §4.1`). When no Primary NS group exists, any query that misses all handlers in `HandlerChain.dispatch` receives **`REFUSED` (`dns.RcodeRefused`)** (`netbird: client/internal/dns/handler_chain.go:263-270`). Therefore:
- Never set `nb-dns` as `dns.final` unless Primary NS is active and D6 is explicitly enabled.
- For **user custom zones** marked `NonAuthoritative`, if a name inside that zone has no local record and no matching NS group / Primary NS, NetBird's chain falls through and returns `REFUSED`. When `nb-dns` receives `REFUSED` for a `NonAuthoritative` zone query (and `accept_default_resolvers == false`), it may either return `REFUSED` or log at debug; in Phase 2 verify whether company non-authoritative custom zones also have a matching NS group or expect fallback to sing-box's `local` resolver.

**Search domains (`accept_search_domain`):** sing-box has no OS-level search-list expansion unless the transport emulates it (`research/05 §3.5`). By default `accept_search_domain` is `false`. If enabled, single-label queries (`!strings.Contains(qname, ".")`) can be expanded against non-`MatchOnly` domains from `CustomZones` (`!SearchDomainDisabled`) and `NameServerGroups` (`SearchDomainsEnabled`), mirroring `protocol/tailscale/dns_transport.go:432-461` (`research/01 §5.1`). Note: expanding single-label names must not hijack Tailscale single-label MagicDNS names; document precedence between `nb-dns` and `ts-dns` if search domains are turned on.

## 4. Dynamic domain-route IP capture

NetBird domain routes (`NetworkType == 3`, placeholder `Network == "192.0.2.0/32"`) have no static IP prefix (`research/05 §1.2, §2.4`). Routing works via a two-stage handshake between NetBird and sing-box:

1. **NetBird side**: `nb-dns` forwards the query to `<lastIP>:53`. NetBird's `DnsInterceptor` (`PriorityDNSRoute=100`) forwards the query (all qtypes) to the chosen routing peer's forwarder port (`22054` or `5353`), receives A/AAAA records, installs each as a `/32` or `/128` WireGuard AllowedIP on that routing peer, and then replies to `nb-dns` (`research/05 §2.4`, `research/02 §3.5`).
2. **sing-box side**: before returning the reply to the app, `nb-dns` checks whether the question name matched an active NetBird domain route. If yes, it extracts all `A` and `AAAA` RRs from `resp.Answer` (calling `Unmap()` on each `netip.Addr`) and updates the endpoint's `dynamicDomainIPs` table **synchronously before returning the DNS response to the app**:
   - If `route.KeepRoute == false`: replace the IP set recorded for `(routeID, qname)` with the newly returned IPs (`research/05 §2.4`).
   - If `route.KeepRoute == true` (always true for Network domain resources, `research/05 §2.4`): union the newly returned IPs into `(routeID, qname)` until the route is removed from `NetworkMap`.
   - Never insert `192.0.2.0/32`.

Because the update completes **before** the DNS reply reaches the iOS app, the app's subsequent `connect()` immediately matches `endpoint.PreferredAddress(ip)` and routes into `nb`, where NetBird's WireGuard AllowedIP is already programmed.

**Legacy dynamic route mode (`RoutingPeerDnsResolutionEnabled == false`):** If the company account disables routing-peer DNS resolution, NetBird's `dynamic` handler resolves routed domains every 1 minute on its own (`research/05 §2.4`). In that case, `nb-dns` will not see the internal 1-minute poll; however, the app's own query for that domain still passes through `nb-dns` (because `Route.Domains` is in `PreferredDomain`), so observing the answer still populates `dynamicDomainIPs` as long as NetBird resolves the domain through a matching NS group or Primary NS. Confirm the company's `RoutingPeerDnsResolutionEnabled` value in the IT questionnaire (`06-auth-identity-and-policy.md`).

## 5. Decision D6: Primary nameserver (route-all DNS)

Decision: **D6** (Owner: Kyujin + IT; Status: **Accepted by owner** (2026-12-07); IT confirms compatibility in #8)

### Context

In NetBird, marking a `NameServerGroup` as `Primary: true` tells official clients to set `RouteAll = true` and send **all** DNS queries on the device to the company's primary nameserver (`research/05 §3.3`). Official NetBird iOS even sets `NEDNSSettings.matchDomains = [""]` (`research/02 §4.3`).

On a dedicated corporate device, sending all DNS to the company resolver matches IT expectations for DNS filtering and logging (`research/05 §3.5`). On Kyujin's **personal** iPhone running three overlays simultaneously, honoring `Primary` globally would send personal internet browsing and non-Tailscale queries to the company DNS server (and would risk breaking Tailscale MagicDNS unless `ts-dns` rules are placed above `nb-dns`).

### Options considered

- **Option D6-A: `accept_default_resolvers: false` by default (recommended).**
  - `nb-dns` honors peer zones, custom zones, match-domain nameserver groups, and domain-route domains, but **ignores** `Primary: true` (does not add `.` to `PreferredDomain`).
  - Personal browsing DNS stays on `local` (ISP / personal resolver); Tailscale names go to `ts-dns`.
  - Disclosed transparently to company IT during sign-off (`06-auth-identity-and-policy.md`).
- **Option D6-B: `accept_default_resolvers: true` by default (match official client).**
  - When management configures a Primary NS, `nb-dns` claims `.` (or sits as `dns.final` behind `ts-dns`), routing all non-Tailscale DNS through the company resolver.
  - Matches corporate DNS logging/filtering policy, at the cost of sending personal phone DNS traffic to the company.

### Recommendation

**Option D6-A (`accept_default_resolvers: false` by default, configurable per profile, documented to IT)** (`research/SYNTHESIS §4 D6`). If IT requires company-wide DNS filtering on any device joining the corporate NetBird network, flipping `"accept_default_resolvers": true` in config enables Option D6-B without code changes (keeping `preferred_by: ["ts-dns"]` ahead of `nb-dns` so Tailscale MagicDNS never leaks to the company resolver).

## 6. DNS leak analysis

| Leak vector | Expected behavior | Mitigation |
|---|---|---|
| Company peer FQDNs (`*.netbird.cloud`, `*.company.internal`) leaking to `local` or `ts-dns` | Must resolve only via `nb-dns` | `preferred_by: ["nb-dns"]` sits ahead of `final: local`. Peer zone is authoritative inside NetBird (`NXDOMAIN` for unknown hosts, never falls back, `research/05 §3.2`). |
| Tailscale names (`*.ts.net`) leaking to `nb-dns` (especially if D6 is enabled) | Must resolve only via `ts-dns` | When `accept_default_resolvers=true`, place `preferred_by: ["ts-dns"]` **above** any catch-all `nb-dns` rule (`04-routing-and-isolation.md`). When `false`, `nb-dns` does not match `*.ts.net`. |
| Personal internet DNS leaking to company resolver | Must stay on `local` | Default `accept_default_resolvers: false` (D6). |
| Overlay peer sending DNS queries through phone's DNS router (`ts` peer querying company names via phone) | Must be blocked | DNS rule index 0: `{"inbound": ["ts", "nb", "wg"], "action": "reject"}` (`research/01 §4.3`, `04-routing-and-isolation.md`). |
| NetBird control-plane DNS (management/signal/relay hostnames) | Uses Go/OS resolver inside NE (NECP-exempt, bypasses sing-box DNS rules, `research/01 §9.2`) | Acceptable: prevents bootstrap loop when `nb` is not yet started; NetBird also caches management domains at `PriorityMgmtCache=150` (`research/05 §3.2`). |
| NetBird `nb` down / `NeedsLogin` | `PreferredDomain` still matches cached zones or clears? | **Keep last-known `PreferredDomain` while in transient reconnect** (returning `SERVFAIL` rather than leaking company internal names to public ISP DNS); clear only on explicit logout/disable. |

## 7. Failure modes

| Failure mode | DNS transport behavior |
|---|---|
| **Management unreachable at startup** | `nb` is not started; no `NetworkMap` loaded yet, so `PreferredDomain` is empty (unless a previous persisted map was loaded). Company names cannot resolve until first sync. |
| **Login expires** | `endpoint.started` becomes `false`. Keep last-known `PreferredDomain` so internal company names fail closed (`SERVFAIL`) rather than leaking to `local` DNS; `Exchange` returns `"NetBird is not ready yet"`. |
| **Network changes** | In-flight UDP queries to `<lastIP>:53` may time out if an upstream NS is unreachable during handoff; sing-box / app retries after `NotifyNetworkChange` sweeps NetBird connections. |
| **Memory pressure** | `dynamicDomainIPs` is bounded by active domain routes; cap per-route retained IP entries (e.g., 1,024 per domain route) to prevent unbounded growth under `keepRoute=true` on CDN-backed domains. |
| **Netmap changes mid-query** | `UpdateConfig` swaps the domain matcher atomically. Queries already in flight complete against `<lastIP>:53`; removed domain routes drop their captured IPs immediately. |
| **Same IP returned by domain route as a `ts` peer** | `Unmap()` + collision check runs on capture; `nb` route rule precedence (`nb` before `ts`) applies and logs a warning (**D10**). |
