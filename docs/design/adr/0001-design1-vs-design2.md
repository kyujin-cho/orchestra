# ADR 0001: Design 1 (embed L4) vs Design 2 (injected `tun.Device` as `FlowOutbound`)

Summary: This ADR covers **Decision D1**: whether the sing-box `netbird` endpoint wraps `client/embed` as an L4-only outbound (Design 1) or injects a virtual `tun.Device` into a forked NetBird engine and exposes it to sing-box as an L3 `adapter.FlowOutbound` / `tun.Port` (Design 2). Because a NetBird fork is already mandatory on iOS and memory is the primary feasibility risk, the recommendation is a staged approach with an explicit, measurable memory and capability gate.

Status: Draft (2026-12-07)
Decision: **D1** (Owner: Kyujin; Status: **Accepted** (2026-12-07, #2))

## Context

In sing-box `v1.15.0-alpha.17`, TUN and the Tailscale netstack run on sing-tun's own Go TCP/IP stack (`tun.Go`), not gVisor (`research/01 §1`, `research/SYNTHESIS §1`). The libbox Apple build does not enable `with_gvisor` (`sing-box: cmd/internal/build_libbox/main.go:66-69`, `research/03 §2`).

NetBird's `client/embed` runs in userspace netstack mode by default (`netbird: client/embed/embed.go:192-199`). Its netstack uses `github.com/netbirdio/wireguard-go/tun/netstack`, which pulls in upstream `gvisor.dev/gvisor` (42 packages) (`research/02 §2.1`, `research/03 §4.2`). NetBird's gVisor is therefore the **only** gVisor in the binary.

Two facts from research change the original handoff's trade-off (`research/SYNTHESIS §1`):
1. A NetBird fork is required even for Design 1 on iOS because `GOOS=ios` ignores `netstack.IsEnabled()`, panics on a nil `NetworkChangeListener`, constructs the iOS DNS server with a nil manager, and tries to bind private DNS upstreams to a nonexistent utun (`research/02 §2.4`).
2. Adding `client/embed` increases idle `phys_footprint` on darwin by ~10 MB before any NetBird client starts, inside an iOS Network Extension budget of 50 MiB (with libbox setting a 40 MiB Go soft memory limit) (`research/03 §7`, `research/04 §1`).

In sing-box `v1.15.0-alpha.17`, L3 forwarding from the TUN inbound to an endpoint uses `adapter.FlowOutbound` + `tun.Port` (`PortAddresses`, `PortMTU`, `AttachReturn`, `DetachReturn`, `WritePackets`) and `router.PreMatch` (`research/01 §3.1`, `sing-box: protocol/wireguard/endpoint.go:202-256`, `sing-box: protocol/tailscale/port.go`).

## Options considered

### Option A: Design 1 only (wrap `client/embed`, L4-only)

- The `netbird` endpoint embeds `endpoint.Adapter` with `Network() = ["tcp", "udp"]`.
- Outbound TCP/UDP goes through `embed.Client.DialContext` and `embed.Client.ListenUDP` (`research/01 §3.2`, `research/02 §2.2`).
- NetBird runs its own gVisor netstack internally. sing-tun terminates L4 from the iOS utun, and NetBird's gVisor terminates L4 again before WireGuard encapsulation.
- Pros:
  - Works unpatched on macOS (`GOOS=darwin`), giving a fast CLI dev harness (`research/02 §2.4`).
  - Minimal patch surface inside NetBird's `client/iface` (only the iOS netstack guards).
  - Outbound-only by construction unless explicit `ListenTCP`/`ListenUDP` listeners are bound, which simplifies isolation (`research/01 §3.2`).
- Cons:
  - Keeps `gvisor.dev/gvisor` in the data path (TCP/UDP buffers, channel endpoint, memory overhead).
  - Double L4 termination: no end-to-end PMTU or TCP options (`research/01 §3.2`).
  - No native L3 ICMP: sing-tun answers ICMP echo locally with a fake reply unless blocked by a reject rule (`research/01 §3.2`). (ICMP ping requires an optional proxy over `Dial("ping4"|"ping6")`, `research/02 §2.3`.)
  - No non-TCP/UDP IP protocols or traceroute (`research/01 §3.2`).

### Option B: Design 2 immediately (injected `tun.Device` as `FlowOutbound`, L3)

- Add a new `device.NewInjectedDevice(tun.Device)` in the NetBird fork implementing `iface.WGTunDevice` (`research/02 §2.5`), adapting wireguard-go's batch `tun.Device` (`Read(bufs, sizes, offset)` / `Write(bufs, offset)`) to sing-box's `tun.Port` (`WritePackets` / `AttachReturn`) (`research/01 §3.1`).
- Implement `adapter.FlowOutbound` on the `netbird` endpoint, mirroring `protocol/wireguard/endpoint.go:202-256` and `protocol/tailscale/port.go`.
- NetBird's `ServiceViaMemory` DNS hooks attach to `FilteredDevice`, not to gVisor (`netbird: client/internal/dns/service_memory.go:51-74`, `research/02 §4.1`). Note: TCP DNS fallback (`client/internal/dns/tcpstack.go`) and `uspfilter/forwarder` still reference gVisor unless also stubbed or bypassed (`research/02 §9`).
- Pros:
  - Removes gVisor from the data path (and potentially from the binary if `tcpstack` and `uspfilter/forwarder` are also build-tagged out).
  - Single L4 stack (iOS kernel to peer); real ICMP, PMTU, and arbitrary IP protocols; no double TCP termination.
  - Matches how sing-box's own `wireguard` and `tailscale` endpoints work (`research/01 §3.1`).
- Cons:
  - Higher initial implementation and debugging risk before the control plane, routing, DNS, and isolation rules are proven.
  - Requires forwarding packets to NetBird's DNS listener IP (`lastIP:53`) through the injected `tun.Device` (or calling NetBird's `HandlerChain` directly via a fork hook) so domain routes still populate AllowedIPs (`research/02 §2.5`, `research/02 §4.2`).
  - Must ensure `JudgeFlow` never exposes an unexpected inbound path (`BlockInbound=true` stays enforced at NetBird's `uspfilter`, plus sing-box's index-0 reject rule).

### Option C: Staged (Design 1 first, measurable decision gate for Design 2)

- Build Design 1 first on macOS CLI (Phase 1–2) and on iOS with the forked NetBird and footprint build tags (Phase 3).
- Measure real iOS Network Extension memory and verify functional requirements with all three overlays active against the real company netmap.
- Promote to Design 2 only if the decision gate triggers.

## Recommendation

**Option C (Staged)** (`research/SYNTHESIS §4 D1`).

Build Design 1 first to validate control-plane connectivity, sync/envelope decoding, `PreferredAddress`/`PreferredDomain`, DNS forwarding, domain-route IP capture, and cross-overlay isolation on macOS without mixing in packet-layer debugging. Because the NetBird fork is already created in Phase 0/1, moving to Design 2 later is a bounded increment (one new `WGTunDevice` type in the fork plus `tun.Port` / `FlowOutbound` on the sing-box endpoint, `research/02 §2.5`).

## Decision gate (Design 1 vs Design 2)

Evaluate at the end of **Phase 3** on the target iPhone running all three overlays (`nb`, `ts`, `wg`) with the real company netmap and footprint tags (D4) applied. Measure with Xcode Memory Gauge, `os_proc_available_memory()`, and sing-box OOM reports (`research/04 §1`, `08-test-plan.md`).

| Metric / Criterion | Stay on Design 1 | Move to Design 2 |
|---|---|---|
| Steady-state `phys_footprint` (3 overlays active, real company netmap, 15 min idle + active browsing) | <= 38 MiB (>= 12 MiB / 24% headroom under 50 MiB limit) | > 40 MiB (< 20% headroom, or hits libbox's 40 MiB soft limit / jetsam kills) |
| Peak `phys_footprint` during netmap update + concurrent TCP/UDP transfers across `nb` and `ts` | <= 43 MiB, zero jetsam kills across 24 h | > 43 MiB, or any `per-process-limit` jetsam kill |
| Data-plane correctness (TCP/UDP latency, throughput, stalls under double L4 termination) | Acceptable for daily work; no stalls on company services | Measurable stalls, broken PMTU, or excessive latency from double L4 |
| ICMP / non-TCP-UDP need | Reject rule (or optional `ping4`/`ping6` proxy) is sufficient | Real end-to-end ICMP or non-TCP/UDP protocols are required |

If **any** row falls in the "Move to Design 2" column after D4 footprint pruning is complete, execute Phase 5 (Design 2). If all rows satisfy "Stay on Design 1", defer Design 2 indefinitely.

## Consequences

- Phase 1 and Phase 2 stay fast and testable on macOS without a custom packet bridge.
- `02-endpoint.md` designs the sing-box endpoint cleanly around `endpoint.Adapter` and `Preferred*`, isolating the transport seam (`DialContext`/`ListenPacket` vs `tun.Port`) so a Design 2 swap does not disturb sync, DNS domain tracking, options, or RPCs.
- Design 1 ships with the ICMP reject rule in `04-routing-and-isolation.md` so `ping` does not falsely succeed.
- If Design 2 is triggered later, `01-netbird-fork.md` already specifies the exact `iface.WGTunDevice` seam and `03-dns.md` notes how DNS forwarding adapts when `GetNet()` is nil.
