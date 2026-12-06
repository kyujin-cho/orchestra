# 09 — Roadmap, Decision Index, and Open Questions

Summary: This document presents the revised phased implementation roadmap replacing `research/00-original-handoff.md §6` (moving the NetBird fork into Phase 0/1 and placing a measurable Design 1 vs Design 2 decision gate at the end of Phase 3), lists all ten decisions (D1–D10) with their owners and canonical locations, and tracks every open question from `research/SYNTHESIS.md §6` with the phase that resolves it.

Status: Draft (2026-12-07)

## 1. Revised phase plan

Why the original plan changed (`research/SYNTHESIS §1`, `00-overview.md §6`):
- The Phase 0 dependency spike (`research/03`) is already done as research: we know the exact `go.mod` fixes, the `daemon.LogLevel` init panic, and the +~10 MB idle footprint.
- A NetBird fork is **mandatory on iOS even for Design 1** (`research/02 §2.4`), so creating the fork moves from "optional Phase 5" into **Phase 0/1**.
- Footprint pruning (D4) starts early alongside the fork so Phase 3 measures realistic iOS memory before deciding whether Design 2 (Phase 5) is needed.

```mermaid
flowchart LR
    P0["Phase 0\nFork Setup & Clean Build\n(NetBird v0.84.1 fork,\nPatches 1-2 + D4 Tier 1)"]
    P1["Phase 1\nnb Endpoint (macOS CLI)\n(Lifecycle, Dial/Listen,\nSync, Preferred*, Isolation)"]
    P2["Phase 2\nnb-dns & Domain Routes\n(Forward <lastIP>:53,\nDynamic IP Capture, D6)"]
    P3["Phase 3\niOS Build, Handoff &\nMemory Measurement\n(Patches 3-5, D4, M2-M4)"]
    Gate{"D1 Decision Gate\n(ADR 0001:\nMemory <= 38-40 MiB\n& 0 jetsam kills?)"}
    P4["Phase 4\nIT Sign-Off & Company SSO\n(D7, D8, real netmap,\nTestFlight D9)"]
    P5["Phase 5 (Conditional)\nDesign 2: FlowOutbound\n(Injected tun.Device,\ndrop gVisor)"]

    P0 --> P1 --> P2 --> P3 --> Gate
    Gate -->|Pass| P4
    Gate -->|Fail| P5 --> P4
```

*Note on Phase 4 timing:* IT discovery (`06-auth-identity-and-policy.md §4`) can start in parallel during Phase 1–2 so IT sign-off is ready before Phase 3's company-netmap memory measurement (M3).

### Phase 0: Fork setup and clean build foundation

- **Deliverables**:
  - Fork `netbirdio/netbird` at tag `v0.84.1` onto branch `sb-ios-embed` (`01-netbird-fork.md`).
  - Apply Fork Patch 1 (iOS + desktop netstack guards), Patch 2 (`client/proto/daemon.proto` rename to `netbird.daemon` + regenerate, [ADR 0002](adr/0002-proto-namespace-conflict.md)), and initial Tier 1 footprint tags (`nb_omit_acme`, `nb_omit_vnc`, `nb_omit_ssh`, `nb_omit_capture`, `nb_omit_metrics`, `nb_omit_tpm`, `nb_omit_socks5`, [ADR 0004](adr/0004-netbird-fork-strategy.md)).
  - Fork `sing-box` at `v1.15.0-alpha.17`, wire `go.mod` (`circl` replace + fork `netbird` replace), add `include/netbird.go` and `include/netbird_stub.go` behind `with_netbird`, and add tags to `cmd/internal/build_libbox/main.go`.
  - Choose fork name and bundle ID (Decision **D9**, `07-build-and-release.md`).
- **Acceptance criteria**:
  - `darwin/arm64` CLI and `ios/arm64` `Libbox.xcframework` (`gomobile bind`) both compile cleanly.
  - `./sing-box version` runs with **zero** `conflictPolicy=warn` ldflag and zero protobuf warnings.
  - `go list -deps` confirms zero NetBird AGPL packages enter the build.
  - Baseline vs pruned darwin `phys_footprint` recorded (M0).

### Phase 1: `netbird` endpoint on macOS CLI (Design 1)

- **Deliverables**:
  - Stand up disposable macOS integration lab: self-hosted `netbird-server` + Headscale + WireGuard (`08-test-plan.md §3`).
  - Apply Fork Patch 5 (decoded netmap / status listener / exit-node controls / `DNSAddress`).
  - Implement `option/netbird.go`, `protocol/netbird/endpoint.go`, and `protocol/netbird/sync.go` (`02-endpoint.md`): async `PostStart` retry loop, `DialContext`/`ListenPacket`, `PreferredAddress`/`PreferredDomain`, single-instance guard, rejected `DialerOptions`, D5 exit-node off-by-default, D10 collision detection.
  - Implement unit test suite (recorded legacy + envelope `SyncResponse` fixtures) and isolation tests (`08-test-plan.md §1–§2`).
- **Acceptance criteria**:
  - `go test -race ./protocol/netbird/...` passes.
  - Single macOS CLI instance joins lab NetBird + Headscale + WireGuard simultaneously; TCP/UDP to all three succeeds through TUN.
  - Automated L4, L3, and DNS isolation tests prove zero cross-overlay forwarding (`ts <-> nb <-> wg`).
  - `ping` to an offline `nb` peer is rejected (no fake local echo reply).

### Phase 2: `netbird` DNS transport and domain routes

- **Deliverables**:
  - Implement `protocol/netbird/dns_transport.go` modelled on `protocol/openconnect/dns_transport.go` (`03-dns.md`, [ADR 0003](adr/0003-dns-forward-not-reimplement.md)).
  - Forward NetBird-scoped queries to `<lastIP>:53` over UDP with `TC=1` TCP fallback.
  - Capture A/AAAA answers for domain routes into `dynamicDomainIPs` synchronously before returning the DNS reply (`keepRoute` honored; `192.0.2.0/32` excluded).
  - Implement D6 `accept_default_resolvers` gating (default `false`).
- **Acceptance criteria**:
  - Peer FQDNs, custom zones, private overlay NS-group upstreams (verifying Patch 1 `ExchangeWithNetstack`), and NetBird domain resources resolve via `nb-dns` and connect through `nb`.
  - Truncated UDP DNS answers succeed via TCP fallback.
  - Non-NetBird queries stay on `local` / `ts-dns` with zero leaks; inbound peer DNS queries are rejected at DNS Rule 0.

### Phase 3: iOS integration, handoff, footprint pruning, and Design 1 vs 2 gate

- **Deliverables**:
  - Apply Fork Patch 3 (`OSName`/`OSVersion` hooks) and Patch 4 (`WithNetEvents` + `SetNetworkAvailable`/`NotifyNetworkChange`).
  - Execute `gopacket/layers` elimination (~7.45 MB dirty BSS, [ADR 0004](adr/0004-netbird-fork-strategy.md)) in the NetBird fork and measure `phys_footprint` delta.
  - Fork and rename `sing-box-for-apple`, wire `Libbox.xcframework`, App Group `config_path` (ensuring empty `StatePath` on iOS), `includeAllNetworks` guardrail, `InterfaceUpdated` -> `netevents` bridge, and NetBird daemon RPCs + status view (`05-ios-integration.md`).
  - Run device tests (lab netmap M2, and company netmap M3 once IT approves, plus 24 h soak M4, ICE candidate audit, and `enforceRoutes` check).
- **Acceptance criteria**:
  - All three overlays run concurrently on a physical iPhone in the single VPN slot.
  - Wi-Fi <-> cellular handoff and sleep/wake recover all three overlays in `<= 30 s`.
  - **Decision Gate D1 ([ADR 0001](adr/0001-design1-vs-design2.md))**: steady-state `phys_footprint <= 38–40 MiB` (>= 20% headroom under 50 MiB), peak `<= 43 MiB`, zero `per-process-limit` jetsam kills over 24 h, acceptable TCP/UDP data-plane behavior.

### Phase 4: IT sign-off, corporate SSO, and TestFlight release

- **Deliverables**:
  - Complete IT questionnaire and written sign-off (`06-auth-identity-and-policy.md §4`), finalizing **D6**, **D7**, and **D8**.
  - Implement in-app OIDC PKCE (`ASWebAuthenticationSession`) / device-code flow registering via `Login(jwt)` to App Group `config_path`, `NetBirdSubmitJWT` / `ExtendAuthSession` renewal, and `UNNotification` (`OPEN_URL`) on expiry (`06-auth-identity-and-policy.md`).
  - Verify honest `PeerSystemMeta` (`OS`, `OSVersion`, `0.84.1-<forkname>`, empty `uiVersion`, `blockInbound=true`) in the company dashboard.
  - Package personal TestFlight build with GPLv3 Corresponding Source tags and BSD-3 / third-party notices (**D9**, `07-build-and-release.md`).
- **Acceptance criteria**:
  - First-time SSO registration and post-expiry re-authentication both complete on-iPhone without a computer.
  - All company posture checks agreed with IT pass without spoofing.
  - Company internal services, personal Tailscale peers, and personal WireGuard hosts all remain simultaneously reachable with zero cross-overlay leakage.

### Phase 5 (conditional): Design 2 (`FlowOutbound` / injected `tun.Device`)

- **Trigger**: Executed **only** if Phase 3 fails the measurable D1 gate in [ADR 0001](adr/0001-design1-vs-design2.md) (memory headroom < 20%, jetsam kills, double-L4 data-plane stalls, or real ICMP/non-TCP-UDP requirement).
- **Deliverables**:
  - Fork Patch 7 (`device_injected.go` wrapping caller `wgbackend.TUN`, in-process `ExchangeDNS` hook, build-tag out gVisor `tcpstack` and `uspfilter/forwarder`).
  - Implement `protocol/netbird/port.go` (`adapter.FlowOutbound` + `tun.Port`) mirroring `protocol/wireguard/endpoint.go:202-256` and `protocol/tailscale/port.go`.
  - Remove Design 1 ICMP reject rule from config; enable `icmp` in `Network()`.
- **Acceptance criteria**:
  - `gvisor.dev/gvisor` no longer appears in `go list -deps` for iOS `libbox`.
  - Real end-to-end ICMP ping works to NetBird peers; all isolation tests (including L3 `PreMatch`) pass.
  - Phase 3 memory checkpoints M3/M4 pass with >= 20% headroom and zero jetsam kills.

## 2. Open decisions index (D1–D10)

All decisions are **Accepted** by the owner (2026-12-07). D1–D5, D9 and D10 via kyujin-cho/orchestra#2; D6–D8 in conversation the same day, with IT still to confirm compatibility in #8. Each links to its single canonical write-up.

| ID | Topic | Recommended option | Owner | Status | Canonical write-up |
|---|---|---|---|---|---|
| D1 | Design 1 (L4) vs Design 2 (L3 `FlowOutbound`) | Staged with Phase 3 memory gate | Kyujin | Accepted | [adr/0001-design1-vs-design2.md](adr/0001-design1-vs-design2.md) |
| D2 | Proto `daemon` package conflict | Rename NetBird `client/proto` in fork | Kyujin | Accepted | [adr/0002-proto-namespace-conflict.md](adr/0002-proto-namespace-conflict.md) |
| D3 | NetBird fork strategy | One branch rebased on release tags (`v0.84.1`) | Kyujin | Accepted | [adr/0004-netbird-fork-strategy.md](adr/0004-netbird-fork-strategy.md) |
| D4 | Footprint reduction & GC | `nb_omit_*` tags + `gopacket/layers` cleanup + libbox soft limit & peer-connect GC | Kyujin | Accepted | [adr/0004-netbird-fork-strategy.md](adr/0004-netbird-fork-strategy.md) |
| D5 | Exit nodes | Off by default; explicit toggle + route rule | Kyujin | Accepted | [04-routing-and-isolation.md#decision-d5-exit-nodes](04-routing-and-isolation.md#decision-d5-exit-nodes) |
| D6 | Primary nameserver (route-all DNS) | Off by default on personal phone, documented to IT | Kyujin + IT | Accepted (owner; IT to confirm) | [03-dns.md#decision-d6-primary-nameserver-route-all-dns](03-dns.md#decision-d6-primary-nameserver-route-all-dns) |
| D7 | Reported version & OS | Real OS/version + `0.84.1-orchestra` + empty `uiVersion` | IT sign-off | Accepted (owner; IT to confirm) | [adr/0005-reported-identity.md](adr/0005-reported-identity.md) |
| D8 | Auth mode & SSO | **Both modes supported**: setup key and in-app PKCE/device flow + `Login(jwt)`, selectable per profile | Kyujin + IT | Accepted (owner; IT to confirm) | [06-auth-identity-and-policy.md#decision-d8-authentication-mode-and-sso-flow](06-auth-identity-and-policy.md#decision-d8-authentication-mode-and-sso-flow) |
| D9 | Fork name & distribution | Rename fork; GPLv3 source + BSD-3 notice per TestFlight; personal-only first | Kyujin | Accepted | [07-build-and-release.md#decision-d9-fork-name-and-distribution](07-build-and-release.md#decision-d9-fork-name-and-distribution) |
| D10 | Same-IP collision (ts vs nb) | Per-peer `/32` matching + exact-`/32` warning (`nb` wins) + `ipPool` remedy | Kyujin | Accepted | [04-routing-and-isolation.md#decision-d10-same-ip-collision-between-tailscale-and-netbird](04-routing-and-isolation.md#decision-d10-same-ip-collision-between-tailscale-and-netbird) |

## 3. Open questions tracker (all `research/SYNTHESIS.md §6` items)

Every item from `research/SYNTHESIS.md §6` is tracked below along with any static verification performed during design authoring and the phase that closes it definitively.

| # | Question (`research/SYNTHESIS.md §6`) | Current state | Phase that resolves it |
|---|---|---|---|
| 1 | Is `nbnetworkmap.EnvelopeToNetworkMap` importable from outside the NetBird module (not under `internal/`)? | **Statically verified YES** in `netbird: shared/management/networkmap/envelope.go:43` (imports only `shared/management/proto` and `shared/management/types`). Fork Patch 5 still exposes the engine's already-decoded map to avoid double work. | **Phase 1** (confirmed in unit/integration tests) |
| 2 | Real NE memory with all three overlays on an older iPhone (the D1 gate). | Unmeasured on iOS device; darwin idle delta is +~10 MB pre-pruning (`research/03 §7`). | **Phase 3** (checkpoints M2–M4 -> D1 gate) |
| 3 | Does ICE on iOS advertise the sing-box `utun` address as a host candidate (`stdnet/filter.go:19` disables `IFaceBlackList` on `ios`)? | Verified disabled in code (`netbird: client/internal/stdnet/filter.go:19`); runtime ICE candidate output untested on iOS. | **Phase 3** (on-device ICE log inspection; Fork Patch 1 mitigation ready) |
| 4 | Does `enforceRoutes` / `includeAllNetworks` change the provider-socket NECP exemption? | `includeAllNetworks=true` is known broken (FB16748087, `research/04 §2`); `enforceRoutes=true` is undocumented and untested on device. | **Phase 3** (on-device test) |
| 5 | Company deployment facts (Cloud vs self-hosted, peer approval, IdP & redirect constraints, `RoutingPeerDnsResolutionEnabled`, Primary NS, posture checks, login expiration). | Captured in the IT questionnaire (`06-auth-identity-and-policy.md §4.1`). | **Phase 4** (start IT discovery during Phase 1–2) |
| 6 | Does the global `cloudflare/circl -> codeberg.org/cunicu/circl` replace affect sing-box protocols in non-Apple builds (`sing-vmess`, `sing-shadowtls`)? | Verified zero `circl` packages in Apple tags (`research/03 §4.3`); non-Apple builds untested. Also moot if `nb_omit_rosenpass` is enabled. | **Phase 0** (compile check on non-Apple tag set, or drop via `nb_omit_rosenpass`) |
| 7 | Behavior of NetBird's netstack resolver for unmatched names without a Primary NS (`NXDOMAIN` vs `SERVFAIL`). | **Statically verified: returns `REFUSED` (`dns.RcodeRefused`)**, neither NXDOMAIN nor SERVFAIL (`netbird: client/internal/dns/handler_chain.go:263-270`). | **Phase 2** (confirmed in live `nb-dns` integration test, including `NonAuthoritative` custom zone fall-through) |
| 8 | Proto diff between `v0.84.1` and `c6e0765ad` before pinning the fork base. | **Statically verified**: zero changes to `management.proto` or `signalexchange.proto`; only `client/proto/daemon.proto` (`force_relay`, `RunningConfig`, `clientRoutesDisabled`) and `proxy_service.proto` (`certificate_issued_at`). `v0.84.1` is safe to pin. | **Phase 0** (tag fork at `v0.84.1`) |

Additional tracked implementation items from research:
- **Swift/Go method-name mismatch (`research/01` Open Q1)**: `usePlatformAutoDetectControl` (`sing-box-for-apple: Library/Network/ExtensionPlatformInterface.swift:253`) vs `UsePlatformAutoDetectInterfaceControl` (`sing-box: experimental/libbox/platform.go:7`). Verify generated `Libbox.h` in **Phase 3**.
- **`github.com/gopacket/gopacket` init BSS check (`research/03 §9 #2`)**: verify in **Phase 3** (or late Phase 0) whether `github.com/gopacket/gopacket` avoids `google/gopacket/layers`'s ~7.45 MB eager init table, or whether replacing the 9 remaining callers is required.
- **`on_demand` DNS-rule `preferred_by` quirk (`research/01` Open Q5)**: `collectDNSRulePreferredBy` appends DNS tags to the outbound reference queue (`sing-box: route/reference_rule.go:116-122`); irrelevant while `nb` does not implement `OnDemandEndpoint`, check before ever enabling `on_demand`.

## 4. Decision log

| Date | Item | Decision | Source |
|---|---|---|---|
| 2026-12-07 | D9 fork name | **`orchestra`**, bundle ID **`dev.bluehouse.orchestra`** | kyujin-cho/orchestra#2 |
| 2026-12-07 | Repo hosting | Forks are **open source (public)**, so public tagged repos satisfy GPLv3 Corresponding Source | #2 |
| 2026-12-07 | Rosenpass | **Not required**: build with `nb_omit_rosenpass`, no `cloudflare/circl` replace (resolves §3 Q6) | #2 |
| 2026-12-07 | D1–D5, D10, ADR 0003 | Confirmed as proposed | #2 |
| 2026-12-07 | D6 | Route-all DNS **off by default** (recommendation) | owner |
| 2026-12-07 | D7 | Real iOS name/version + **`0.84.1-orchestra`**, empty `uiVersion` (recommendation) | owner |
| 2026-12-07 | D8 | **Support both** setup-key and in-app SSO registration, selectable per profile | owner |

| 2026-12-07 | D6–D8 network-owner answers | Self-hosted only; setup key + SSO; server-defined login expiration; posture checks enforced; no primary nameserver for now; Rosenpass off; version must pass posture | #8 |

D6–D8 are compatible with the network owner's answers. Remaining follow-ups (which checks apply, SSO redirect or device flow, `RoutingPeerDnsResolutionEnabled`, peer approval) are tracked in #8.
