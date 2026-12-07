# 08 — Test Plan and Verification Matrix

Summary: This document defines the verification strategy across unit tests, cross-overlay isolation tests (L4, L3, DNS, and host-flow), a disposable macOS integration environment (self-hosted NetBird + Headscale + WireGuard), iOS device testing and memory-budget measurements, and explicit acceptance criteria per phase.

Status: Draft (2026-12-07)

## 1. Unit tests and fixtures

Never commit real setup keys, JWTs, WireGuard private keys, or Tailscale auth keys (`research/00 §7`). Store sanitized JSON/protobuf fixtures under `protocol/netbird/testdata/`.

### 1.1 Recorded `SyncResponse` fixtures

Capture two real `SyncResponse` payloads from the self-hosted lab (keys and hostnames redacted):
- `sync_legacy_v0.pb` / `.json`: `Version == 0`, populated `SyncResponse.NetworkMap`.
- `sync_envelope_v1.pb` / `.json`: `Version == 1`, empty `SyncResponse.NetworkMap`, populated `SyncResponse.NetworkMapEnvelope` (`research/SYNTHESIS §3`).

Both fixtures must include:
- Overlay v4 (`100.x.y.z/16`) and optional v6 (`fd...::/64`) in `PeerConfig`.
- Online `remotePeers` and `offlinePeers`.
- Static IPv4/IPv6 routes, a server route where `Route.Peer == ownPubKey` (must be excluded), an exit node `0.0.0.0/0` with `skipAutoApply=false` (must be excluded when `accept_exit_node=false`), and a domain route (`NetworkType=3`, `Network="192.0.2.0/32"`, `Domains=["app.corp.example", "*.internal.example"]`, both `keepRoute=false` and `keepRoute=true`).
- `DNSConfig` with authoritative peer zone, a `NonAuthoritative` user custom zone, a match-domain NS group, and a `Primary: true` NS group.

### 1.2 Unit test cases (`protocol/netbird/...`)

| Test | Assertion |
|---|---|
| `TestSyncDecodeBothFormats` | Legacy `NetworkMap` and `NetworkMapEnvelope` produce identical `routeSnapshot` (`PreferredAddress` and `PreferredDomain`). |
| `TestPreferredAddressExclusions` | `192.0.2.0/32` is **never** in `PreferredAddress`; own server routes are excluded; `0.0.0.0/0` and `::/0` are excluded when `accept_exit_node=false`; `disable_client_routes=true` leaves only overlay + `<lastIP>`. |
| `TestDynamicDomainRouteCapture` | Observing A/AAAA answers for a routed domain adds normalized (`Unmap()`) IPs synchronously; `keepRoute=false` replaces previous IPs on new answer; `keepRoute=true` accumulates until route removal; non-routed domains do not mutate `dynamicDomainIPs`; cap per route prevents unbounded growth. |
| `TestPrimaryNSPolicyD6` | With `accept_default_resolvers=false`, `PreferredDomain("example.com") == false` even when a Primary NS group exists; company zones, match domains, and domain routes still return `true`. With `accept_default_resolvers=true`, returns `true` for arbitrary domains. |
| `TestCollisionDetectionD10` | Overlapping `/16` with non-identical `/32` peers produces **no** collision warning; identical `/32` in `ts` and `nb` logs `WARN` and sets `CollisionWarning`; identical self-IP logs `ERROR`. |
| `TestRejectedDialerOptions` | Setting `detour`, `bind_interface`, `routing_mark`, `network_strategy`, or `domain_resolver` fails `NewEndpoint` with a clear error (`02-endpoint.md §2.2`). |
| `TestSingleInstanceGuard` | Constructing/initializing two `netbird` endpoints in one process returns `"only one netbird endpoint is supported per process"`. |
| `TestIOSStatePathGuard` | Under `GOOS=ios` (or via injectable OS check), non-empty `state_path` is cleared before calling `embed.New` and logs a warning (`05-ios-integration.md §2`). |
| `TestRaceConditionSweep` | Run `go test -race ./protocol/netbird/...` while hammering `PreferredAddress`, `PreferredDomain`, `DialContext`, `UpdateConfig`, `dynamicDomainIPs`, and `Stop` concurrently. |

## 2. Isolation test suite (L4, L3, DNS, and host-flow)

Automated integration tests proving the hard isolation invariant (`04-routing-and-isolation.md`, `research/01 §4.3`):

| Test scenario | Path tested | Expected result |
|---|---|---|
| `ts -> nb` TCP & UDP | Remote `ts` peer opens TCP/UDP connection addressed to a `nb` peer IP or company routed IP | **Dropped** at Route Rule 0 (`inbound: ["ts","nb","wg"]`, `action: reject, method: drop`). Zero packets reach `nb.DialContext`. |
| `ts -> wg` TCP & UDP (L3 `FlowOutbound`) | Remote `ts` peer sends packets addressed to a `wg` subnet IP | **Dropped** in `Router.PreMatch` at Route Rule 0. Zero packets reach `wg.WritePackets`. |
| `wg -> ts` and `wg -> nb` | Remote `wg` peer sends TCP/UDP/ICMP addressed to `ts` or `nb` peer IPs | **Dropped** at Route Rule 0. |
| `nb -> ts` and `nb -> wg` | Remote `nb` peer attempts TCP/UDP to phone or `ts`/`wg` IPs | Blocked at NetBird `uspfilter` (`block_inbound=true`); even with `block_inbound=false` in a synthetic test, dropped at Route Rule 0. |
| `ts -> nb-dns` (cross-overlay DNS) | Remote `ts` peer sends DNS query (UDP/53 or `PeerDNSQueryHandler`) for a company NetBird FQDN | **Rejected** at DNS Rule 0 (`inbound: ["ts","nb","wg"]`, `action: reject`). Zero queries forwarded to `nb-dns` or `<lastIP>:53`. |
| Host-flow verification (`JudgeHostFlow` caveat) | Remote `ts` peer sends packet to `ts`'s **own** overlay IP | Documented behavior: takes `JudgeHostFlow` to host TUN only; confirm **zero** forwarding to `nb`, `wg`, or `direct` (`research/01 §4.3 pitfall 3`). |
| ICMP to `nb` in Design 1 | Local app runs `ping <offline-nb-peer>` | Returns ICMP reject/unreachable (does **not** return a fake echo reply from `tun.Go`, `04-routing-and-isolation.md §2.3`). |

## 3. macOS integration lab (self-hosted, zero company risk)

Develop and test Phases 1–3 against a completely throwaway lab before ever touching the company network (`research/00 §7`, `research/05 §7`):

1. **Self-hosted NetBird**:
   - Deploy the single-container `netbirdio/netbird-server` stack via `getting-started.sh` (choice `[0]` built-in Traefik + Let's Encrypt; needs a Linux VM with 1 vCPU / 2 GB RAM, public domain, TCP 443, UDP 3478; embedded Dex IdP at `/oauth2`) (`research/05 §7`).
   - Provision:
     - One reusable setup key (dev/test) + one Dex SSO user with 5-minute login expiration (expiry tests).
     - Peer A (Linux): routing peer advertising static route `10.200.0.0/24`, an auto-apply exit node (`0.0.0.0/0`), and a Network with a domain resource (`echo.lab.internal`) exercising the routing-peer DNS forwarder (port `22054`).
     - Peer B (Linux): plain peer hosting an HTTP echo server on its overlay IP.
     - DNS config: peer zone (`netbird.selfhosted`), one `NonAuthoritative` custom zone, one match-domain NS group (`corp-dns.lab` -> private DNS server behind Peer A, testing Patch 1 `ExchangeWithNetstack`), and a toggleable Primary NS group (testing D6).
2. **Self-hosted Headscale (Tailscale)**:
   - Run `headscale/headscale` in Docker (`research/05 §7`).
   - Run two test profiles:
     - **Non-colliding**: `prefixes.v4` set to a `/16` outside NetBird's `/16`.
     - **Deliberate collision**: `prefixes.v4` set to overlap NetBird's `/16` and assign one Headscale node the exact same `/32` as NetBird Peer B (verifying D10 detection, warning, and `nb` precedence).
3. **Plain WireGuard server**:
   - One Linux container hosting WireGuard on UDP `51820` with subnet `10.10.0.0/24` and an HTTP echo service.
4. **macOS CLI harness (`GOOS=darwin`)**:
   - Run the single `sing-box` fork binary connecting to all three lab overlays simultaneously (run TUN tests only in a disposable VM or tear down cleanly after each run).

## 4. iOS device matrix and memory tests

### 4.1 Device matrix

| Device tier | Why test here |
|---|---|
| **Primary target iPhone** (Kyujin's daily iPhone, latest iOS) | Real daily-driver validation, real company netmap, 24 h soak test. |
| **Older / tighter-RAM iPhone** (if available, e.g., 4 GB RAM device or older iOS 16–18) | Confirms 50 MiB NE limit behavior and worst-case jetsam margin (`research/04 §1`, `research/SYNTHESIS §6 #2`). |

### 4.2 Memory measurement protocol (`research/04 §1`, `05-ios-integration.md §6`)

The step-by-step procedure, the in-app instrumentation (Tools → Debug → Memory Diagnostics) and the analyzer (`scripts/analyze-memory.py`) are in [device-test-runbook.md](device-test-runbook.md).

Record `phys_footprint` (Xcode Memory Gauge / `footprint` on `.memgraph`) and `os_proc_available_memory()` at each stage:

| Checkpoint | Condition | Pass criterion |
|---|---|---|
| M0 (Darwin CLI baseline) | `./sing-box version` before and after each D4 `nb_omit_*` / `gopacket` patch | Quantify exact `phys_footprint` reduction per patch vs unpruned +~10 MB delta (`research/03 §7`). |
| M1 (iOS baseline) | NE running `ts` + `wg` only (no `nb`) | Reference baseline on target iPhone. |
| M2 (iOS 3-overlay lab) | `ts` + `wg` + `nb` (lab netmap, idle 15 min) | `phys_footprint <= 38 MiB` (>= 12 MiB available). |
| M3 (iOS 3-overlay company netmap) | `ts` + `wg` + `nb` (real company netmap, 15 min idle + active TCP/UDP browsing + DNS queries) | Steady-state `<= 38 MiB`, peak `<= 43 MiB` ([ADR 0001](adr/0001-design1-vs-design2.md) gate). |
| M4 (24 h soak & handoff) | 24 h normal daily usage: 10+ Wi-Fi <-> cellular transitions, sleep/wake cycles, netmap updates | **Zero** `JetsamEvent-*.ips` (`per-process-limit`); all three overlays recover within `<= 30 s` after each handoff. |

### 4.3 iOS-specific functional checks (resolving SYNTHESIS §6 #3 and #4)

- **ICE candidate check (`SYNTHESIS §6 #3`)**: enable debug logging on `nb` during Phase 3 on iOS and inspect ICE host candidates gathered by `netbirdio/ice/v4`. Verify whether sing-box's `utun` IP appears; if yes, enable the iOS interface-name filter in Fork Patch 1 and re-verify.
- **`enforceRoutes` / `includeAllNetworks` check (`SYNTHESIS §6 #4`)**: test on device with `enforceRoutes=true` (and confirm `includeAllNetworks=true` triggers the UI warning and stays off by default).

## 5. Acceptance criteria per phase

| Phase | Pass criteria (summary; full sequencing in `09-roadmap.md`) |
|---|---|
| **Phase 0** (Fork & build foundation) | NetBird fork off `v0.84.1` with Patches 1–2 (`ios-netstack` + proto rename) and initial `nb_omit_*` tags compiles into sing-box for both `darwin/arm64` and `ios/arm64` (`gomobile bind`) with **zero** `conflictPolicy=warn` ldflag and **zero** AGPL packages in `go list -deps`. |
| **Phase 1** (`nb` endpoint on macOS CLI) | All unit tests pass with `-race`. Single `sing-box` process connects to lab NetBird + Headscale + WireGuard simultaneously. `curl` succeeds to NetBird peer, NetBird static route, Headscale peer, and WireGuard host. All isolation tests (L4/L3/DNS) reject cross-overlay traffic. ICMP to offline `nb` peer is rejected (no fake echo). |
| **Phase 2** (`nb-dns` + domain routes) | Peer FQDNs, custom zones, private overlay NS-group domains, and NetBird domain resources (`echo.lab.internal`) resolve through `nb-dns` and route through `nb` (AllowedIPs + `dynamicDomainIPs` verified). TCP fallback verified on >512 B truncated DNS response. Zero DNS leaks to `nb-dns` or `local` under D6 default (`accept_default_resolvers=false`). |
| **Phase 3** (iOS build, handoff, & memory gate) | Renamed app runs all three overlays on a physical iPhone. Wi-Fi <-> cellular handoff and sleep/wake recover all three overlays within `<= 30 s`. Checkpoints M2–M4 recorded; **Design 1 vs Design 2 gate** ([ADR 0001](adr/0001-design1-vs-design2.md)) evaluated with real data. |
| **Phase 4** (IT sign-off & company SSO) | IT questionnaire and sign-off checklist (`06-auth-identity-and-policy.md §4`) completed. Honest `PeerSystemMeta` verified in company dashboard (D7). First-time SSO login and re-auth after login expiry succeed on-phone without a computer (D8). |
| **Phase 5** (Design 2, conditional) | Executed **only** if Phase 3 fails the D1 gate. `netbird` implements `FlowOutbound` + `tun.Port`; `gvisor.dev/gvisor` removed from iOS binary; real ICMP works; M3/M4 pass with >= 20% headroom. |
