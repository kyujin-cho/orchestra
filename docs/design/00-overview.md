# 00 — System Overview

Summary: This document defines the goals, non-goals, hard isolation constraints, system architecture, and component map for adding a `netbird` endpoint to a personal sing-box fork so one iPhone can connect simultaneously to company NetBird, personal Tailscale, and personal WireGuard from iOS's single packet-tunnel VPN slot. It also records what changed relative to the pre-research handoff.

Status: Draft (2026-12-07)

## 1. Goals

Run three overlay networks **simultaneously** on one iPhone inside a single `NEPacketTunnelProvider` hosted by a renamed fork of `sing-box-for-apple` (`research/00 §1`, `research/04 §4`):

| Overlay | Owner | sing-box Endpoint | Purpose |
|---|---|---|---|
| NetBird | Company (management/signal/relay; Cloud or self-hosted, likely SSO) | `nb` (`netbird`, new) | Reach company peers, routed networks, and internal DNS |
| Tailscale | Personal tailnet | `ts` (`tailscale`, existing) | Reach personal devices and MagicDNS |
| Plain WireGuard | Personal server | `wg` (`wireguard`, existing) | Reach personal WireGuard subnet |

iOS permits only one active enterprise-class `NETunnelProviderManager` at a time (`research/04 §4`), so the three official apps cannot coexist. Consolidating them into one libbox-backed Network Extension removes the single-slot limitation while keeping all control and relay planes off-device (each overlay talks only to its own control/relay servers, `research/00 §1`).

## 2. Non-goals

- Public App Store distribution (personal Xcode sideload or private TestFlight only; GPLv3 + naming rules in `07-build-and-release.md`).
- Upstreaming to SagerNet (not a design constraint; selected NetBird fork patches may go upstream to NetBird).
- Android or desktop GUI support. The macOS CLI (`GOOS=darwin`) serves only as a fast development and integration-test harness (`research/00 §1`).
- Acting as a NetBird routing peer, exit node, SSH server, or VNC server (`client/embed` forces `DisableServerRoutes=true`, `research/02 §1.1`; `BlockInbound=true` is the default).

## 3. Hard constraints

1. **Strict cross-overlay isolation (`research/00 §1`, `research/01 §4.3`):** Traffic arriving from any overlay (`ts`, `nb`, `wg`) must **never** be forwarded into another overlay, the internet, or the local DNS router. Enforced by index-0 reject rules in both route and DNS tables, `BlockInbound=true` on NetBird, and automated isolation tests (`04-routing-and-isolation.md`, `08-test-plan.md`).
2. **50 MiB iOS Network Extension memory ceiling (`research/04 §1`):** Whole-process `phys_footprint` (Go heap, stacks, dirty BSS/`__DATA`, Swift/NE) must stay safely under 50 MiB, targeting >= 20% headroom (<= 40 MiB steady state). libbox sets a 40 MiB Go soft memory limit and 50% GC (`sing-box: experimental/libbox/setup.go:100-111`).
3. **Honest corporate identity and IT sign-off (`research/00 §8`, `adr/0005-reported-identity.md`):** Never spoof official NetBird client identifiers or versions to pass posture checks. Obtain company IT sign-off before joining the production company network (`06-auth-identity-and-policy.md`).
4. **Licensing compliance (`research/05 §8`, `07-build-and-release.md`):** Rename the sing-box and app forks (sing-box GPLv3 additional naming clause), ship Corresponding Source for every TestFlight build, and carry NetBird's BSD-3 notice. No AGPL NetBird server code enters the client build.

## 4. System context diagram

```mermaid
flowchart LR
    subgraph iPhone["iPhone (Single iOS VPN Slot)"]
        Apps["iOS Apps"]
        HostApp["Containing App (Swift)\nSSO PKCE/Device Login,\nStatus UI, App Group + Keychain"]
        subgraph NE["NEPacketTunnelProvider (libbox / Go, 50 MiB cap)"]
            UTUN["utun -> sing-box TUN Inbound\n(sing-tun tun.Go stack)"]
            Router["sing-box Router + DNS Router\nIndex-0 Isolation Rules\npreferred_by Routing"]
            NB["Endpoint: nb\n(NetBird fork client/embed)\n+ netbird DNS transport"]
            TS["Endpoint: ts\n(sagernet/tailscale tsnet)\n+ tailscale DNS transport"]
            WG["Endpoint: wg\n(sagernet/wireguard-go)"]
            Direct["Outbound: direct"]
        end
        Apps -->|"IP packets + DNS"| UTUN
        UTUN --> Router
        Router -->|"preferred_by nb"| NB
        Router -->|"preferred_by ts"| TS
        Router -->|"ip_cidr / preferred_by wg"| WG
        Router -->|"final"| Direct
        HostApp <-->|"command.sock + App Group + Keychain"| NE
    end

    NB -->|"NECP-exempt raw sockets\n(gRPC mgmt/signal, ICE/WG, Relay)"| NBNet["Company NetBird\nMgmt / Signal / Relay / Peers"]
    TS -->|"NECP-exempt sockets\n(Control, DERP, Magicsock)"| TSNet["Personal Tailscale\nControl / DERP / Peers"]
    WG -->|"NECP-exempt UDP"| WGNet["Personal WireGuard Server"]
    Direct -->|"NECP-exempt"| Internet["Public Internet"]
```

Key architectural invariants shown above:
- **No VPN loop on iOS:** Because `includeAllNetworks` is kept `false` (default), Apple's NECP exempts sockets opened by the `NEPacketTunnelProvider` process from the tunnel's own routes (`research/01 §9.2`, `research/04 §2`). NetBird's raw sockets go straight out the physical interface without a custom dialer.
- **Single gVisor in Design 1:** sing-box `v1.15.0-alpha.17` Apple builds use `tun.Go` and link no gVisor (`research/01 §1, §6.2`). NetBird's `client/embed` brings `gvisor.dev/gvisor` as the only gVisor in the NE (`research/03 §4.2`). If Design 2 is triggered at the Phase 3 memory gate (`adr/0001-design1-vs-design2.md`), NetBird attaches as an L3 `adapter.FlowOutbound` / `tun.Port`.

## 5. Component map

| Component | Repo / Location | Responsibility | Design doc |
|---|---|---|---|
| NetBird fork (`v0.84.1` base) | Fork of `netbirdio/netbird` | iOS netstack guards, proto package rename, OS/version ctx hooks, `netevents` hook, decoded netmap/status accessor, `nb_omit_*` footprint tags, optional Design 2 device | `01-netbird-fork.md` |
| `netbird` endpoint | `sing-box` fork: `option/netbird.go`, `protocol/netbird/`, `include/netbird*.go` | Embed lifecycle, async start/retry, `DialContext`/`ListenPacket`, `PreferredAddress`/`PreferredDomain`, sync polling/subscription, single-instance guard, daemon status/login RPCs | `02-endpoint.md` |
| `netbird` DNS server | `sing-box` fork: `protocol/netbird/dns_transport.go` | `DNSTransportWithPreferredDomain`; forwards NetBird domains to `<lastIP>:53` (UDP + TCP fallback); captures dynamic domain-route IPs; enforces D6 primary-NS policy | `03-dns.md` |
| Routing & isolation policy | Profile JSON + router rules | Index-0 `inbound` reject (route + DNS), `preferred_by` ordering, ICMP reject for L4 `nb`, D5 exit-node toggle, D10 ts/nb collision handling | `04-routing-and-isolation.md` |
| iOS app & NE shell | Renamed fork of `sing-box-for-apple` | `Libbox.xcframework` wiring, App Group config paths, shared keychain, `NWPathMonitor` bridging, SSO login flow, AuthURL notifications, memory telemetry | `05-ios-integration.md` |
| Auth, identity & IT policy | App + NetBird fork + IT process | Setup key vs SSO (D8), expiry UX, honest `PeerSystemMeta` (D7), IT questionnaire | `06-auth-identity-and-policy.md` |
| Build, deps & release | `go.mod`, `build_libbox`, TestFlight | Module resolution, build tags, proto conflict fix (D2), size tracking, GPLv3/BSD-3 compliance (D9) | `07-build-and-release.md` |
| Verification & roadmap | Unit, macOS, and iOS test suites | Isolation verification, macOS self-hosted lab, iOS memory measurement, phased gates | `08-test-plan.md`, `09-roadmap.md` |

## 6. What changed vs the original handoff (`research/00-original-handoff.md`)

Research across all three pinned trees (`sing-box v1.15.0-alpha.17`, `netbird v0.84.1` / `c6e0765ad`, `sing-box-for-apple dev@09a1dae`) overturned several original assumptions (`research/SYNTHESIS §1–§3`):

| Topic | Original handoff assumption | Verified reality | Design impact |
|---|---|---|---|
| When a NetBird fork is needed | Optional, deferred to Phase 5 (Design 2 only) | **Mandatory in Phase 0/1 for iOS**: `GOOS=ios` ignores netstack mode, panics on nil `NetworkChangeListener`, passes nil `DnsManager`, and breaks private DNS upstreams (`research/02 §2.4`) | Fork starts in Phase 0/1 (`01-netbird-fork.md`, `09-roadmap.md`) |
| gVisor duplication | "Two gVisor stacks in the process" | **Only one gVisor** (NetBird's `gvisor.dev/gvisor`): sing-box 1.15 replaced gVisor with `tun.Go` and omits `with_gvisor` on Apple (`research/01 §1`, `research/03 §4.2`) | Never enable `with_gvisor`; Design 2 targets `adapter.FlowOutbound` / `tun.Port`, not a gVisor link endpoint (`adr/0001-design1-vs-design2.md`) |
| Protobuf init conflict | Unknown | **Init panic**: both repos define `daemon.LogLevel` in `package daemon;` (`research/03 §5`) | Rename NetBird's `client/proto` package in fork (`adr/0002-proto-namespace-conflict.md`) |
| NetBird `go.mod` replaces | WireGuard and pion/ICE replaces must be copied | Only **`circl` -> `cunicu/circl`** is needed (plus `libdns/route53` bump to `v1.6.3` unless `encryption/route53.go` is pruned) (`research/03 §4.3, §5`) | Cleaner `go.mod`; `nb_omit_acme` can remove route53/AWS entirely (`07-build-and-release.md`) |
| Idle memory cost | Unquantified | **+~10 MB `phys_footprint` at idle** on darwin before any peer starts (~7.45 MB is `gopacket/layers` BSS dirtied in `init()`) (`research/03 §7`) | Footprint pruning (`D4`) is first-class design work, not late tuning (`adr/0004-netbird-fork-strategy.md`) |
| NetBird DNS approach | Reimplement zones and NS groups from `SyncResponse` | **Must forward** to NetBird's in-memory resolver (`<lastIP>:53`) so `DnsInterceptor` populates WireGuard AllowedIPs for domain routes (`research/02 §3.5, §4.2`) | Forwarding transport with domain-route IP capture (`adr/0003-dns-forward-not-reimplement.md`, `03-dns.md`) |
| `SyncResponse` format | Plain `NetworkMap` | Client sends `HighestSyncMessageVersion = ComponentNetworkMap` by default; server may send `NetworkMapEnvelope` (`research/SYNTHESIS §3`) | Decode envelope (or expose decoded map from fork) (`02-endpoint.md`) |
| iOS ICE interface filter | Assumed `IFaceBlackList` hides `utun` | Blacklist is **disabled on iOS** (`netbird: client/internal/stdnet/filter.go:19`); only `WGDetector` runs (`research/02 §6`, `research/SYNTHESIS §2`) | Test on device whether sing-box `utun` is advertised as an ICE host candidate (`05-ios-integration.md`, `08-test-plan.md`) |
| `StatePath` on iOS | Pass App Group `state_path` | Passing non-empty `StatePath` on iOS redirects to empty `mobileDependency.StateFilePath` (`research/02 §2.4`) | Never pass `StatePath` on iOS (`05-ios-integration.md`) |
| Host-flow isolation edge | Assumed route rules cover all ingress | Packets to an endpoint's own overlay IP take `JudgeHostFlow` directly to the host TUN without route rules (`research/01 §4.3`) | Acceptable (reaches phone only, never another overlay); explicitly documented and tested (`04-routing-and-isolation.md`) |
