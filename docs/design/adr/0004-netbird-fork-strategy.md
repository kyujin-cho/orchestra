# ADR 0004: NetBird fork strategy and iOS memory footprint reduction

Summary: This ADR covers **Decision D3** (how to structure and maintain the mandatory NetBird fork) and **Decision D4** (how to reduce NetBird's binary and memory footprint inside the 50 MiB iOS Network Extension limit). Because `client/embed` fails or panics under `GOOS=ios` and adds ~10 MB idle `phys_footprint` before a peer starts, a minimal, tag-rebased NetBird fork with modular footprint build tags and targeted GC tuning is proposed.

Status: Draft (2026-12-07)
Decisions: **D3**, **D4** (Owner: Kyujin; Status: **Accepted** (2026-12-07, #2))

## Context

Two verified findings invalidate the original handoff's assumption that a NetBird fork is optional until Phase 5 (`research/SYNTHESIS §1 #1, #4`):

1. **Fork is mandatory for iOS (`research/02 §2.4`, `research/03 §5`):**
   - `client/iface/iface_new_ios.go:12-21` ignores `netstack.IsEnabled()` and always requires a utun fd.
   - `client/internal/engine.go:2296-2300` dereferences a nil `NetworkChangeListener` on `GOOS=ios` (panic).
   - `client/internal/engine.go:2328-2330` constructs `NewDefaultServerIos` with a nil `DnsManager`.
   - `client/internal/dns/upstream_ios.go:73-94` binds private DNS upstreams to `iface.Name()` via `IP_BOUND_IF`, which does not exist in netstack mode.
   - `client/proto/daemon.proto:9` collides with sing-box's `daemon.LogLevel` and panics at `init()` (see `adr/0002-proto-namespace-conflict.md`).
   - `client/embed` lacks hooks for iOS OS name/version context keys (posture checks), `netevents` (Wi-Fi/cellular handoff), and push netmap/status notifications (`research/02 §1.1, §3.2, §6, §8`).

2. **Idle memory and binary bloat threaten the 50 MiB NE budget (`research/03 §7`, `research/04 §1`):**
   - Adding `client/embed` adds **+13.7 MB** to the stripped darwin CLI (+437 packages), **+17.6 MB** to the iOS arm64 static library (+443 packages), and **~10 MB idle `phys_footprint`** before `embed.New` is even called (`research/03 §7`).
   - Breakdown of major uninvited dependencies in the embed graph (`research/02 §9`, `research/03 §7`):
     - `github.com/google/gopacket/layers`: **~7.45 MB BSS** dirtied at `init()` + 466 KB init heap (imported by 10 non-test files across `uspfilter`, `conntrack`, `wgproxy`, `dns/service_memory`, `util/capture`; verified via `git grep` in `netbird`).
     - `encryption` (`encryption/route53.go`, `encryption/letsencrypt.go`): pulls `libdns/route53`, 52 `aws-sdk-go-v2` packages, 23 `smithy-go` packages, `certmagic`, `acmez`, and `zerossl` (and caused the `libdns/route53` v1.5.0 compile break, `research/03 §5`).
     - `client/vnc/server` (~158 KB) and `client/ssh/server` (~91 KB + `gliderlabs/ssh`, `sftp`, `pty`), linked unconditionally via `client/internal/engine_vnc*.go` and `engine_ssh.go`.
     - `client/internal/metrics` (`prometheus/client_golang`, ~57 KB) and `client/internal/tpm` (`google/go-tpm`).
     - Duplicate stacks: `netbirdio/wireguard-go` alongside `sagernet/wireguard-go`, and upstream `quic-go` alongside `sagernet/quic-go` (`research/03 §4.2`).
   - NetBird's official iOS SDK survives the 50 MiB cap by setting `debug.SetGCPercent(5)`, calling `runtime.GC()` after each peer connects, persisting sync responses to disk, and lowering conntrack caps (`research/02 §6`). libbox sets a 40 MiB Go soft memory limit and `SetGCPercent(50)` (`research/04 §1`).

## Decision D3: NetBird fork strategy

### Options considered

- **Option D3-A: One long-lived fork branch rebased onto stable NetBird release tags (starting at `v0.84.1`).**
  - Keep patches small, atomic, and grouped by purpose (one commit or topic stack per capability: iOS netstack guards, proto rename, OS/version hooks, netevents hook, status/netmap accessor, footprint build tags, and later Design 2 device if triggered).
  - Upstream generic improvements (`iface_new_ios.go` netstack guard, `engine.go` nil guards, `nb_omit_*` build tags) when stable.
- **Option D3-B: Vendor NetBird inside the sing-box fork and edit in place.**
  - Avoids a third repository, but bloats the sing-box git repo with hundreds of NetBird packages, makes rebasing NetBird updates painful, and complicates GPLv3/BSD-3 license boundary tracking (`07-build-and-release.md`).
- **Option D3-C: Fork NetBird and strip it down into a bespoke minimal client library.**
  - Cuts maximum size, but diverges immediately from upstream NetBird protocol changes (such as `NetworkMapEnvelope` deltas or relay updates) and creates high maintenance burden for a personal project.

### Recommendation (D3)

**Option D3-A (one long-lived fork branch rebased on stable NetBird tags, starting from `v0.84.1`)** (`research/SYNTHESIS §4 D3`).

The verified proto diff between `v0.84.1` and `main` (`c6e0765ad`) contains zero changes to `management.proto` or `signalexchange.proto` (only `force_relay` and `RunningConfig` in `daemon.proto`, plus `certificate_issued_at` in `proxy_service.proto`), confirming `v0.84.1` is a clean, stable base. Full patch specifications and rebase rules are in `01-netbird-fork.md`.

## Decision D4: Footprint reduction and GC policy

### Options considered

- **Option D4-A: Incremental, data-driven pruning via opt-out build tags + GC policy tuning.**
  - Introduce opt-out build tags in the NetBird fork mirroring Tailscale's `ts_omit_*` convention in `sing-box: cmd/internal/build_libbox/main.go:66` (`nb_omit_vnc`, `nb_omit_ssh`, `nb_omit_acme`, `nb_omit_capture`, `nb_omit_metrics`, `nb_omit_tpm`, `nb_omit_socks5`, and optionally `nb_omit_rosenpass` / `nb_omit_relay_quic`).
  - Separately address `google/gopacket/layers` (~7.45 MB BSS dirtied at `init()`): because 10 non-test files import it (not just `util/capture`), either replace those callers with lightweight header parsing (or `gvisor.dev/gvisor/pkg/tcpip/header` where gVisor is already linked) or evaluate whether `github.com/gopacket/gopacket` avoids the 7.45 MB eager init table.
  - Measure `phys_footprint` on darwin and iOS after each step; stop once Phase 3 meets the >= 20% headroom target.
  - GC policy: keep libbox's 40 MiB `debug.SetMemoryLimit` and `SetGCPercent(50)` as the baseline (avoid globally forcing `SetGCPercent(5)`, which increases CPU for Tailscale and sing-box), and trigger a bounded `runtime.GC()` after NetBird peer connect bursts (mirroring `netbird: client/internal/peer/conn.go:908-910`) plus keep NetBird's disk-backed `syncstore` and mobile conntrack caps (`defaults_mobile.go`). Re-evaluate lowering `SetGCPercent` only if Phase 3 measurements require it.
- **Option D4-B: No pruning; rely purely on `debug.SetMemoryLimit` and `SetGCPercent(5)`.**
  - Cannot reclaim the ~7.45 MB of `gopacket/layers` BSS (static dirty pages cannot be freed by GC, and GC must scan pointer-bearing BSS on every cycle, `research/03 §7`). High risk of jetsam kills under 50 MiB.
- **Option D4-C: Eliminate all duplicate stacks up front (unify wireguard-go and quic-go).**
  - Extremely invasive because `sagernet/wireguard-go` and `netbirdio/wireguard-go` have diverged APIs (ICE bind, `FilteredDevice`, `tun.Port`). Not justified unless Design 2 + D4-A still miss the 50 MiB budget.

### Recommendation (D4)

**Option D4-A (modular `nb_omit_*` build tags + targeted `gopacket/layers` elimination + measured GC policy)** (`research/SYNTHESIS §4 D4`).

Priority order by expected `phys_footprint` savings per unit of patch complexity:
1. **`nb_omit_acme`** (gate `encryption/route53.go` and `encryption/letsencrypt.go`): tiny patch (2 files), drops 75+ AWS/smithy/certmagic packages and eliminates the `libdns/route53` conflict.
2. **`nb_omit_vnc`, `nb_omit_ssh`, `nb_omit_capture`, `nb_omit_metrics`**: small file-level build-tag stubs; removes VNC, SSH server, packet capture, and Prometheus.
3. **`gopacket/layers` removal** (biggest single memory win: **~7.45 MB dirty BSS + 466 KB init heap**): audit `github.com/gopacket/gopacket` first; if it also allocates eager 65,536-entry tables, replace the 10 non-test importers in the fork with minimal header parsing.
4. **Optional second tier (only if Phase 3 headroom is still < 20%)**: `nb_omit_rosenpass` (also removes the global `circl` replace), `nb_omit_relay_quic` (drops the duplicate `quic-go` stack, using WebSocket relay only), and `Performance.PreallocatedBuffersPerPool` tuning.

## Consequences

- Phase 0/1 creates the NetBird fork repository tagged off `v0.84.1` and wires sing-box's `go.mod` to it (or a `replace` pointing to the fork tag).
- Every footprint tag is enabled in `cmd/internal/build_libbox/main.go` alongside `with_netbird`, keeping non-Apple upstream NetBird builds unchanged.
- `01-netbird-fork.md` tracks the exact patch inventory, files touched, and upstreamability of each patch.
- `08-test-plan.md` specifies the before/after `phys_footprint` measurements required to validate each pruning step.
