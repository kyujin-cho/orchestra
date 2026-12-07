# Design Documentation: NetBird Endpoint for sing-box (iOS Multi-Overlay)

> Project **orchestra**. Repos: `kyujin-cho/orchestra` (this app), `kyujin-cho/orchestra-core` (sing-box fork) and `kyujin-cho/orchestra-netbird` (NetBird fork). Work is tracked in epic [#1](https://github.com/kyujin-cho/orchestra/issues/1). The research notes in `research/` are the evidence behind these docs. They refer to the upstream source trees by name, not to any local path.

Summary: This directory contains the architecture and engineering design documents for adding a `netbird` endpoint and DNS transport to a personal fork of sing-box (`v1.15.0-alpha.17`), running simultaneously alongside `tailscale` and `wireguard` inside a single iOS `NEPacketTunnelProvider`. Every technical claim is grounded in `research/SYNTHESIS.md`, `research/01`–`05`, or direct read-only inspection of the pinned source trees. All ten design decisions (D1–D10) are **Accepted** by the owner (2026-12-07); IT still confirms D6–D8 compatibility.

Status: Draft (2026-12-07)

## Pinned baselines

- **sing-box**: `v1.15.0-alpha.17` (`fcb5e9cd7`)
- **NetBird**: fork base `v0.84.1` (cross-checked against `main` `c6e0765ad`)
- **App shell**: `sing-box-for-apple` (`dev` @ `09a1dae`, 1.15.0-alpha.17)

## Reading order & document index

Start with `00-overview.md`, then read the numbered design docs in order. ADRs hold the full option analysis for key architectural decisions and are linked from the design docs.

| Document | Scope | Canonical Decisions | Status |
|---|---|---|---|
| [00-overview.md](00-overview.md) | Goals, non-goals, isolation constraints, system context diagram, component map, changes vs original handoff | — | Draft (2026-12-07) |
| [01-netbird-fork.md](01-netbird-fork.md) | Why a NetBird fork is mandatory, patch inventory, footprint tags, Design 2 seam, rebase & upstream policy | Links to D2, D3, D4, D7 | Draft (2026-12-07) |
| [02-endpoint.md](02-endpoint.md) | `netbird` endpoint options, lifecycle stages, async start/retry, Dial/ListenPacket, `Preferred*` sets, sync/envelope decoding, daemon RPC surface, single-instance guard | Links to D1, D5, D10 | Draft (2026-12-07) |
| [03-dns.md](03-dns.md) | `netbird` DNS server type, forwarding to `<lastIP>:53`, TCP fallback, dynamic domain-route IP capture, primary-NS policy, leak analysis | **D6** | Draft (2026-12-07) |
| [04-routing-and-isolation.md](04-routing-and-isolation.md) | Isolation invariants, exact route & DNS rule sets, host-flow caveat, ICMP reject rule, exit nodes, ts/nb collision handling, full 3-overlay config example | **D5**, **D10** | Draft (2026-12-07) |
| [05-ios-integration.md](05-ios-integration.md) | libbox build wiring, App Group paths (no `StatePath` on iOS), `includeAllNetworks`, `NWPathMonitor` -> `netevents` bridging, login UX, memory budget & measurement, handoff | Links to D1, D4, D8 | Draft (2026-12-07) |
| [06-auth-identity-and-policy.md](06-auth-identity-and-policy.md) | Setup key vs SSO, expiry handling, reported identity & posture checks, IT questionnaire & sign-off checklist | **D8** (links to D7) | Draft (2026-12-07) |
| [07-build-and-release.md](07-build-and-release.md) | Exact `go.mod` diff, build tags, Go toolchain, proto conflict, binary size & idle memory deltas, fork naming, GPLv3/BSD-3 obligations, TestFlight | **D9** (links to D2, D4) | Draft (2026-12-07) |
| [08-test-plan.md](08-test-plan.md) | Unit fixtures, L4/L3/DNS isolation tests, macOS self-hosted NetBird + Headscale lab, iOS device matrix, memory tests, phase acceptance criteria | — | Draft (2026-12-07) |
| [09-roadmap.md](09-roadmap.md) | Revised phased execution plan, Design 1 vs 2 gate, decision index (D1–D10), and open questions tracker (all SYNTHESIS §6 items) | Index of D1–D10 | Draft (2026-12-07) |
| [device-test-runbook.md](device-test-runbook.md) | On-device procedure for #22: build/install, M2–M4 memory checkpoints, handoff and sleep/wake timing, ICE audit, `enforceRoutes`, posture checks, D1 gate evaluation with `scripts/analyze-memory.py` | Evaluates D1 | Ready to run (2026-12-07) |
| [REVIEW-NOTES.md](REVIEW-NOTES.md) | Research inconsistencies noticed, direct source verifications made during doc authoring, and questions for Kyujin | — | Draft (2026-12-07) |

### Architecture Decision Records (`adr/`)

| ADR | Topic | Canonical Decisions | Status |
|---|---|---|---|
| [adr/0001-design1-vs-design2.md](adr/0001-design1-vs-design2.md) | Design 1 (`embed` L4) vs Design 2 (injected `tun.Device` as `FlowOutbound`) + measurable Phase 3 gate | **D1** | Accepted (2026-12-07) |
| [adr/0002-proto-namespace-conflict.md](adr/0002-proto-namespace-conflict.md) | Resolving the `daemon.LogLevel` protobuf registration panic | **D2** | Accepted (2026-12-07) |
| [adr/0003-dns-forward-not-reimplement.md](adr/0003-dns-forward-not-reimplement.md) | Forwarding NetBird DNS to `<lastIP>:53` instead of reimplementing zones | Architecture | Accepted (2026-12-07) |
| [adr/0004-netbird-fork-strategy.md](adr/0004-netbird-fork-strategy.md) | Long-lived tag-rebased NetBird fork + `nb_omit_*` footprint reduction & GC policy | **D3**, **D4** | Accepted (2026-12-07) |
| [adr/0005-reported-identity.md](adr/0005-reported-identity.md) | Honest OS/version reporting and posture checks (`<nbver>-<forkname>`) | **D7** | Accepted (owner; IT to confirm) (2026-12-07) |

## Decision ownership quick index (D1–D10)

Every decision appears in full in exactly one canonical location and is marked **Proposed** or **Accepted** (see `09-roadmap.md §2`).

| ID | Decision | Recommended option | Owner | Canonical write-up |
|---|---|---|---|---|
| D1 | Design 1 (L4) vs Design 2 (L3 `FlowOutbound`) | Staged: Design 1 first, Phase 3 memory gate | Kyujin | [adr/0001-design1-vs-design2.md](adr/0001-design1-vs-design2.md) |
| D2 | Proto `daemon` package conflict | Rename NetBird's `client/proto` package in fork | Kyujin | [adr/0002-proto-namespace-conflict.md](adr/0002-proto-namespace-conflict.md) |
| D3 | NetBird fork strategy | One tag-rebased branch off `v0.84.1` | Kyujin | [adr/0004-netbird-fork-strategy.md](adr/0004-netbird-fork-strategy.md) |
| D4 | Footprint reduction & GC | `nb_omit_*` build tags + `gopacket/layers` cleanup + libbox soft limit & peer-connect GC | Kyujin | [adr/0004-netbird-fork-strategy.md](adr/0004-netbird-fork-strategy.md) |
| D5 | Exit nodes | Off by default; explicit toggle + route rule | Kyujin | [04-routing-and-isolation.md#decision-d5-exit-nodes](04-routing-and-isolation.md#decision-d5-exit-nodes) |
| D6 | NetBird primary nameserver (route-all DNS) | Off by default on personal multi-overlay phone, documented to IT | Kyujin + IT | [03-dns.md#decision-d6-primary-nameserver-route-all-dns](03-dns.md#decision-d6-primary-nameserver-route-all-dns) |
| D7 | Reported version & OS | Real OS/version + `0.84.1-<forkname>` + empty `uiVersion` | IT sign-off | [adr/0005-reported-identity.md](adr/0005-reported-identity.md) |
| D8 | Auth mode & SSO | Setup key for dev; in-app PKCE/device flow + `Login(jwt)` for company SSO | Kyujin + IT | [06-auth-identity-and-policy.md#decision-d8-authentication-mode-and-sso-flow](06-auth-identity-and-policy.md#decision-d8-authentication-mode-and-sso-flow) |
| D9 | Fork name & distribution | Rename fork; GPLv3 source + BSD-3 notice per TestFlight build; personal-only first | Kyujin | [07-build-and-release.md#decision-d9-fork-name-and-distribution](07-build-and-release.md#decision-d9-fork-name-and-distribution) |
| D10 | Same-IP collision (ts vs nb) | Longest-prefix + runtime exact-/32 warning (nb wins) + `ipPool`/range remedies | Kyujin | [04-routing-and-isolation.md#decision-d10-same-ip-collision-between-tailscale-and-netbird](04-routing-and-isolation.md#decision-d10-same-ip-collision-between-tailscale-and-netbird) |

## Glossary

| Term | Meaning in this project |
|---|---|
| **Design 1** | Wrapping NetBird `client/embed` as an L4-only sing-box endpoint (`tcp`, `udp`), keeping NetBird's internal gVisor netstack. |
| **Design 2** | Injecting a virtual `tun.Device` into the NetBird fork and implementing sing-box's L3 `adapter.FlowOutbound` + `tun.Port`. |
| **`DnsInterceptor`** | NetBird's default domain-route handler (`PriorityDNSRoute=100`); forwards matching DNS queries to the chosen routing peer's forwarder (port 22054 or 5353) and installs returned A/AAAA records as WireGuard AllowedIPs before replying. |
| **Endpoint** | A sing-box protocol with both inbound and outbound behavior (`tailscale`, `wireguard`, and the new `netbird`). |
| **`FlowOutbound` / `tun.Port`** | sing-box `v1.15` L3 packet-forwarding interfaces between the TUN inbound and endpoints (`wireguard`, `tailscale`, and Design 2 `netbird`). |
| **Host flow (`JudgeHostFlow`)** | sing-box path forwarding packets addressed to an endpoint's own overlay IP straight to the host TUN port without evaluating route rules. |
| **libbox** | sing-box's gomobile Go-to-Swift/ObjC bridge (`experimental/libbox`), compiled to `Libbox.xcframework`. |
| **NE (`NEPacketTunnelProvider`)** | iOS Network Extension packet-tunnel process, subject to a ~50 MiB jetsam `phys_footprint` ceiling and a single active enterprise VPN slot. |
| **NECP** | Apple's Network Extension Control Policy; exempts sockets created inside the `NEPacketTunnelProvider` process from its own tunnel routes when `includeAllNetworks` is `false`. |
| **`NetworkMapEnvelope`** | NetBird's component-based sync payload (`SyncResponse.Version == 1`), decoded locally via `nbnetworkmap.EnvelopeToNetworkMap`. |
| **`phys_footprint`** | Darwin/iOS physical memory footprint measured by jetsam (Go heap + stacks + dirty BSS/`__DATA` + Swift/NE allocations). |
| **`preferred_by`** | sing-box rule matcher querying an endpoint's `OutboundWithPreferredRoutes` (route rules) or a DNS server's `DNSTransportWithPreferredDomain` (DNS rules). |
| **`ServiceViaMemory`** | NetBird's in-process DNS server in netstack/userspace mode, intercepting UDP/TCP packets to `<overlay broadcast - 1>:53` via `uspfilter`. |
| **SFI** | Upstream `sing-box-for-apple` iOS app name (must be renamed in this fork per sing-box's GPLv3 name clause). |
| **`tun.Go`** | `sing-tun`'s native Go TCP/IP stack used by sing-box `v1.15` Apple builds (replaces gVisor). |
