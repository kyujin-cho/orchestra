# ADR 0003: Forward NetBird DNS to NetBird's in-memory resolver rather than reimplementing zones

Summary: This ADR records the architectural choice for the sing-box `netbird` DNS server type: forward queries for NetBird-owned domains to NetBird's own in-memory resolver (`<lastIP>:53`) through `client.DialContext`, rather than reimplementing custom zones, nameserver groups, and DNS-route interception in sing-box from `SyncResponse`. Forwarding is mandatory for NetBird domain routes to work because only NetBird's resolver installs AllowedIPs for resolved domain-route targets.

Status: Draft (2026-12-07)
Decision: Architecture decision (Owner: Kyujin; Status: **Accepted** (2026-12-07, #2))

## Context

The original handoff proposed implementing a sing-box `netbird` DNS server that answers A/AAAA records directly from `SyncResponse.NetworkMap.DNSConfig.CustomZones` and forwards match-domain queries to `NameServerGroups` upstreams (`research/00 §6 Phase 2`).

Code inspection of NetBird overturned that plan (`research/02 §3.5, §4.1–4.2`, `research/05 §2.4, §3.2–3.5`, `research/SYNTHESIS §1 #6`):
1. In userspace/netstack mode, NetBird's engine always runs `ServiceViaMemory` (`netbird: client/internal/dns/server.go:229-231`, `service_memory.go:29-41`), bound to the overlay network's last usable host IP (broadcast minus 1, e.g., `100.x.255.254:53` for a `/16`) via `uspfilter` UDP and TCP packet hooks.
2. In Design 1, `embed.Client.DialContext(ctx, "udp"|"tcp", "<lastIP>:53")` reaches that in-memory resolver directly (`research/02 §4.1`).
3. NetBird **domain routes** (and Network domain resources) use `DnsInterceptor` (`netbird: client/internal/routemanager/dnsinterceptor/handler.go:79-82, 182-198, 219-265`). When a DNS query for a routed domain passes through NetBird's resolver, `DnsInterceptor` forwards the query (all qtypes) to the chosen routing peer's forwarder port (22054 or 5353) and adds every returned A/AAAA record as a WireGuard AllowedIP on that routing peer **before** returning the reply.
4. `client/embed` exposes no API to program WireGuard AllowedIPs from outside NetBird (`research/02 §4.2`).

## Options considered

### Option A: Forward NetBird domains to NetBird's in-memory resolver (`<lastIP>:53`)

- The sing-box `netbird` DNS transport reads the decoded `NetworkMap` to build only the **matching scope** (`PreferredDomain`: peer zone, custom zones, match-domain NS domains, DNS-route domains including wildcards, overlay reverse PTR zones, and optionally root `.` per D6).
- On `Exchange(ctx, msg)`, it forwards the raw DNS query to `<lastIP>:53` via `endpoint.DialContext("udp", ...)` with TCP fallback when `TC=1` (truncated).
- When the queried name matches a NetBird domain route, the transport observes A/AAAA answers in the returned `dns.Msg` and updates the endpoint's dynamic `PreferredAddress` IP set (honoring `keepRoute`) so sing-box routes subsequent packets for those IPs into `nb` (`research/SYNTHESIS §5`, `03-dns.md`).
- Pros:
  - **Domain routes work**: NetBird's `DnsInterceptor` sees every query, queries the routing peer's forwarder, and programs WireGuard AllowedIPs automatically (`research/02 §3.5, §4.2`).
  - Automatically inherits NetBird's full handler-chain priority order (`MgmtCache 150 > DNSRoute 100 > Local custom zones 75 > Match-domain NS 50 > Primary NS 1`), `NonAuthoritative` fall-through (`Zero` header bit), peer PTR synthesis, and upstream demotion/racing (`research/05 §3.2`).
  - Minimal code in sing-box (modelled on `protocol/openconnect/dns_transport.go` rather than `protocol/tailscale/dns_transport.go`, `research/01 §5.2`).
- Cons:
  - Requires patching NetBird's upstream DNS resolver in netstack mode (`upstream_ios.go` on iOS and `upstream_general.go` on darwin) so overlay-routed NS upstreams dial via `ExchangeWithNetstack` instead of failing on a missing utun or leaking onto the host interface (`research/02 §2.4, §4.1`; verified in `netbird: client/internal/dns/upstream_ios.go:73-82` and `upstream_general.go:40-48`).
  - NetBird's netstack resolver has no root fallback handler (`research/02 §4.1`). Unmatched names with no Primary NS return `REFUSED` (`netbird: client/internal/dns/handler_chain.go:266-267`), so sing-box DNS rules must only route NetBird-owned names to it (unless D6 enables Primary NS).
  - If Design 2 is later adopted (`GetNet() == nil`), forwarding must either send UDP/TCP packets into the injected `tun.Device` to `<lastIP>:53` or call NetBird's `HandlerChain` through a fork hook (`01-netbird-fork.md`).

### Option B: Reimplement NetBird DNS inside sing-box from `SyncResponse`

- Parse `CustomZones`, `NameServerGroups`, and `Routes[].Domains` in sing-box and answer/forward them directly using sing-box's own `dns/transport` primitives.
- Pros:
  - Avoids one internal hop through NetBird's `ServiceViaMemory`.
- Cons:
  - **Breaks NetBird domain routes / Network domain resources**: sing-box cannot program WireGuard AllowedIPs inside NetBird, so packets dialed to the resolved IP are dropped by WireGuard (`research/02 §3.5, §4.2`).
  - Duplicates complex, evolving NetBird semantics: `NonAuthoritative` fall-through, `ForwarderPort` 5353 vs 22054 negotiation, HA routing-peer selection for DNS forwarding, upstream demotion, and reverse PTR synthesis (`research/05 §2.4, §3.2`).

## Recommendation

**Option A (Forward to NetBird's in-memory resolver)** (`research/SYNTHESIS §1 #6, §5`).

Forwarding is not merely simpler; it is the only design that preserves NetBird domain routes without rewriting NetBird's route manager.

## Consequences

- `03-dns.md` specifies the forwarding transport, TCP fallback, dynamic domain-route IP capture, and primary-nameserver gating (D6).
- `01-netbird-fork.md` includes patches to `client/internal/dns/upstream_ios.go` and `client/internal/dns/upstream_general.go` so tunnel-routed NS group upstreams use `ExchangeWithNetstack` in netstack mode.
- The `netbird` DNS server must never be used as `dns.final` unless Primary NS forwarding is intentionally enabled (D6), because unmatched names return `REFUSED` in netstack mode (`netbird: client/internal/dns/handler_chain.go:266-267`).
