# 04 — Routing, Isolation, Exit Nodes, and Collision Handling

Summary: This document specifies the non-negotiable cross-overlay isolation invariants, the exact sing-box `v1.15.0-alpha.17` route and DNS rule sets, the `JudgeHostFlow` host-flow caveat, the ICMP mitigation for Design 1, **Decision D5** (exit node policy), **Decision D10** (Tailscale vs NetBird IP collision handling), and a complete worked 3-overlay configuration example.

Status: Draft (2026-12-07)

## 1. Isolation invariants

Hard project constraint (`research/00 §1`, `research/01 §4.3`):
1. **No overlay-to-overlay forwarding**: no packet, TCP/UDP flow, or DNS query that enters sing-box from `ts`, `nb`, or `wg` may ever be routed to another overlay (`ts`, `nb`, `wg`) or to `direct`.
2. **No cross-overlay DNS resolution**: no DNS query arriving from `ts`, `nb`, or `wg` may be resolved by the phone's DNS router (which could expose company internal names to a personal tailnet peer, or vice versa).
3. **Outbound-only NetBird peer**: `nb` runs with `block_inbound: true` (which also forces `DisableServerRoutes=true`, `research/05 §5`) and binds no inbound listeners in Design 1 (`02-endpoint.md §5.3`).

### 1.1 How ingress attribution works in sing-box `v1.15.0-alpha.17`

Verified in `research/01 §4.2`:

| Ingress path | `metadata.Inbound` | `metadata.InboundType` | Source cite |
|---|---|---|---|
| Tailscale L4 inbound from peer | `"ts"` (endpoint tag) | `"tailscale"` | `sing-box: protocol/tailscale/endpoint.go:883-884, 907-908` |
| Tailscale L3 / `PreMatch` from peer | `"ts"` | `"tailscale"` | `sing-box: protocol/tailscale/port.go:81` |
| Tailscale DNS packet hijack / peer DNS query | `"ts"` | `"tailscale"` | `sing-box: protocol/tailscale/port.go:87-88`, `endpoint.go:1043-1044` |
| WireGuard L4 / L3 / DNS from peer | `"wg"` | `"wireguard"` | `sing-box: protocol/wireguard/endpoint.go:235, 241-242, 260-261, 282-283` |
| NetBird (Design 1: none; Design 2 / future inbound) | `"nb"` | `"netbird"` | `02-endpoint.md §5.3` |
| Phone apps via iOS `utun` | `"tun-in"` (TUN tag) | `"tun"` | `sing-box: protocol/tun/inbound.go:611` |

The `inbound` rule item matches `metadata.Inbound` directly (`sing-box: route/rule/rule_item_inbound.go:25-27`) and accepts endpoint tags without runtime restriction (`research/01 §4.2`).

## 2. Exact isolation and routing rule set

```mermaid
flowchart TD
    In["Incoming Flow / Packet"] --> R0{"Route Rule 0:\ninbound in [ts, nb, wg]?"}
    R0 -->|Yes| Drop["REJECT (method: drop)"]
    R0 -->|No (tun-in)| R1["Rule 1: action = sniff"]
    R1 --> R2{"Rule 2:\nprotocol == dns?"}
    R2 -->|Yes| Hijack["action = hijack-dns -> DNS Router"]
    R2 -->|No| R3{"Rule 3 (Design 1):\nnetwork == icmp &\nip_cidr in nb ranges?"}
    R3 -->|Yes| ICMPRej["REJECT (no fake echo)"]
    R3 -->|No| R4{"Rule 4:\npreferred_by [nb]?"}
    R4 -->|Yes| OutNB["route -> nb"]
    R4 -->|No| R5{"Rule 5:\npreferred_by [ts]?"}
    R5 -->|Yes| OutTS["route -> ts"]
    R5 -->|No| R6{"Rule 6:\npreferred_by [wg]?"}
    R6 -->|Yes| OutWG["route -> wg"]
    R6 -->|No| Final["final -> direct"]
```

### 2.1 Mandatory rule ordering invariants (`research/01 §4.3`)

1. **Index 0 of `route.rules`**: `{"inbound": ["ts", "nb", "wg"], "action": "reject", "method": "drop"}`.
   - Must come **before** `sniff`, `hijack-dns`, `resolve`, and every `preferred_by` / `ip_cidr` rule.
   - Placing `hijack-dns` earlier would allow a `ts` peer to resolve company DNS through `nb-dns`. Placing `sniff` earlier would let untrusted peer traffic trigger protocol sniffing.
   - `method: "drop"` avoids sending RSTs and avoids default-reject flood throttling log noise (50 rejects / 30 s, `research/01 §4.3 pitfall 7`).
2. **Index 0 of `dns.rules`**: `{"inbound": ["ts", "nb", "wg"], "action": "reject"}`.
   - Blocks `ts` `PeerDNSQueryHandler` queries and `NewDNSPacket` hijacks that go directly to the DNS router without passing through `route.rules` (`research/01 §2.4, §4.3 pitfall 6`).
3. **Endpoint control-plane traffic**: `ts` (control/DERP/magicsock), `wg` (peer UDP), and `nb` (mgmt/signal/relay/ICE) do **not** traverse `route.rules`; they use `DefaultDialer` or raw OS sockets exempted by NECP (`research/01 §4.3 pitfall 4, §9.2`). Isolation rules therefore neither break nor need bypass exceptions for control traffic.
4. **Hairpin (`ts -> ts`)**: rejected by index 0 above, which is desirable on a client-only phone. If ever needed later, insert a narrower rule before index 0 (`research/01 §4.3 pitfall 8`).

### 2.2 Known gap: `JudgeHostFlow` (host-addressed packets)

Verified in `research/01 §2.4, §4.3 pitfall 3`:
- For `FlowOutbound` endpoints (`ts` and `wg`), a packet from a remote peer whose destination IP is **this endpoint's own overlay IP** is intercepted **before** `adapter.JudgeFlow` (`sing-box: protocol/tailscale/port.go:47-53`, `protocol/wireguard/endpoint.go:227-233`) and passed to `adapter.JudgeHostFlow` (`sing-box: adapter/host.go:16-47`), which forwards it at L3 straight into the host TUN port **without evaluating `route.rules`**.
- **Security impact**: such a packet can only reach local sockets bound on the iPhone itself (it is **never** forwarded to another overlay or out to the internet), so the overlay-to-overlay isolation invariant still holds (`research/SYNTHESIS §5`).
- **For `nb`**: in Design 1, `nb` is not a `FlowOutbound` and `block_inbound: true` drops peer-initiated packets inside NetBird's `uspfilter` before they ever reach sing-box. If Design 2 is later adopted, `block_inbound: true` still drops them inside NetBird's `uspfilter`.
- **Action**: document this caveat explicitly and include a test in `08-test-plan.md` confirming host-flow behavior does not cross overlays.

### 2.3 ICMP behavior in Design 1

In Design 1, `nb` is L4-only (`Network() = ["tcp", "udp"]`). Without a dedicated ICMP rule, `Router.PreMatch` returns `PreMatchContinue` -> `ActionAccept`, and `sing-tun`'s `tun.Go` stack calls `answerEcho`, synthesizing a **fake local ICMP echo reply** (`sing-box: sing-tun/stack_go_engine.go:822-834, 1124-1146`, `research/01 §3.2`). Running `ping <netbird-peer>` would appear to succeed even when the peer is offline.

Mitigation (`research/01 §3.2, §4.3`):
- Ship `{"network": "icmp", "ip_cidr": ["<netbird overlay + routed prefixes>"], "action": "reject"}` in `route.rules` (using default reject, **never** `"method": "reply"`, because `reply` returns a nil error and falls back to `Continue` for ICMP, `sing-box: route/rule/rule_action.go:431-432`).
- This returns an honest ICMP reject/unreachable error instead of a lie.
- Optional future extension: proxy ICMP echo through `embed.Client.Dial("ping4"|"ping6", ip)` (`research/02 §2.3`), or eliminate the limitation altogether if Design 2 is adopted ([ADR 0001](adr/0001-design1-vs-design2.md)).

## 3. Decision D5: Exit nodes

Decision: **D5** (Owner: Kyujin; Status: **Accepted** (2026-12-07, #2))

### Context

In NetBird, exit nodes are routes with prefix `0.0.0.0/0` (and paired `::/0`). Unless `skipAutoApply` is set by management, NetBird's route manager **auto-selects an exit node** in netstack mode (`netbird: client/internal/routemanager/manager.go:744-762`, `research/02 §3.4`, `research/05 §2.5`). If `0.0.0.0/0` were included in `nb.PreferredAddress`, then `{"preferred_by": ["nb"], "outbound": "nb"}` would silently capture **all** internet traffic on the phone, including traffic intended for `direct` or `wg`.

### Options considered

- **Option D5-A: Off by default; explicit toggle + explicit route handling (recommended).**
  - `option/netbird.go` sets `accept_exit_node: false` by default.
  - On startup and every sync update, when `accept_exit_node == false`, the endpoint calls the fork's `DeselectAllExitNodes()` (Patch 5) and **never** inserts `0.0.0.0/0` or `::/0` into `PreferredAddress`.
  - When the user explicitly turns on an exit node (via `accept_exit_node: true` + `exit_node: "<NetID>"`, or via the `SetNetBirdExitNode` daemon RPC), the fork selects that exit node and the user routes desired traffic to `nb` explicitly (either by enabling `0.0.0.0/0` in a dedicated exit-node mode or via an explicit route rule / outbound selector).
- **Option D5-B: Follow management `skipAutoApply` automatically.**
  - Rejected because a company admin adding an auto-apply exit node would unexpectedly hijack all personal phone traffic and break multi-overlay routing priorities.

### Recommendation

**Option D5-A (off by default; explicit user toggle and explicit routing)** (`research/SYNTHESIS §4 D5`).

## 4. Decision D10: Same-IP collision between Tailscale and NetBird

Decision: **D10** (Owner: Kyujin; Status: **Accepted** (2026-12-07, #2))

### Context

Both overlays allocate IPv4 addresses out of CGNAT `100.64.0.0/10` (`research/04 §7`, `research/05 §4`):
- Tailscale assigns across the entire `100.64.0.0/10` (reserving `100.100.100.100` for MagicDNS, `100.100.0.0/24`, and `100.115.92.0/23`).
- NetBird assigns each account a random `/16` inside `100.64.0.0/10` (64 possible `/16`s, `netbird: management/server/types/network.go:19-58`).
- Every NetBird `/16` lies completely inside Tailscale's `/10`. Each Tailscale peer has roughly a 1/64 chance of landing inside the company's NetBird `/16` (`research/04 §7`).
- IPv6 does not collide structurally: Tailscale uses `fd7a:115c:a1e0::/48`, while NetBird picks a random ULA `/64` (`research/04 §7`, `research/05 §4`).

### Options considered

- **Option D10-A: Longest-prefix separation + exact-`/32` detection & warning (`nb` wins) + operational remedies (recommended).**
  - **Non-identical IPs inside the same `/16`**: Tailscale's `PreferredAddress` checks `LocalBackend.PeerForIP(addr)` (exact per-peer `/32`s and subnet routes, `sing-box: protocol/tailscale/endpoint.go:949-955`, `research/01 §2.6`). If `nb.PreferredAddress` uses **per-peer `/32`s** (plus `<lastIP>/32` for DNS and static routed prefixes) instead of the whole `/16`, then a Tailscale node sitting in the same `/16` as NetBird **does not collide at all** unless its exact `/32` is also assigned to a NetBird peer!
  - Note: even if the whole NetBird `/16` is included in `nb.PreferredAddress`, putting per-peer `/32` matching (or evaluating `ts` exact peer `/32` vs `nb` `/16`) separates non-identical hosts. **Design choice**: populate `nb.PreferredAddress` with **per-peer `/32`s + `<lastIP>/32` + static routes + dynamic domain-route IPs** (option noted in `research/05 §2.7 item 1`: WireGuard drops packets to non-map overlay IPs anyway), while keeping the full NetBird `/16` only for the ICMP reject rule or when no peer list is available.
  - **Exact same `/32` in both overlays** (unresolvable at L3): detect at every NetBird `NetworkMap` update (and Tailscale reconfig), log a `WARN`, surface `CollisionWarning` in the UI, and let **`nb` win** by placing `preferred_by: ["nb"]` before `preferred_by: ["ts"]` (`research/00 §3`, `research/SYNTHESIS §4 D10`).
  - **Duplicate self-IP check**: if this device's own `nb` IP equals its own `ts` IP, log `ERROR` and surface a prominent warning (requires re-addressing one node).
  - **Permanent remedies**: (1) configure Tailscale `nodeAttrs` `ipPool` (`https://tailscale.com/kb/1304/ip-pool`) on the personal tailnet to exclude the company's NetBird `/16` (least disruptive: personal tailnet is under Kyujin's control); or (2) ask the NetBird admin to change `Settings.NetworkRange` (disruptive: renumbers all company peers, `research/05 §4`).
- **Option D10-B: Refuse to start the second endpoint on any `/16` overlap.**
  - Rejected because a `/16` overlap with Tailscale's `/10` is guaranteed by construction even when zero host IPs actually collide.

### Recommendation

**Option D10-A (per-peer `/32` preferred matching + exact-`/32` collision warning with `nb` priority + Tailscale `ipPool` remedy)** (`research/SYNTHESIS §4 D10`).

*iOS TUN `includedRoutes` note (`research/04 §7`):* In iOS `NEPacketTunnelNetworkSettings`, keep stable covering routes (e.g., `0.0.0.0/0` or covering CGNAT/private ranges managed by sing-box `auto_route`) rather than pushing dynamic per-peer `/32`s to iOS on every netmap update, which causes `setTunnelNetworkSettings` churn. Let sing-box's router perform the `/32` split internally.

## 5. Worked example configuration (all three overlays)

All credentials and company domains below are placeholders.

```json
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      { "type": "local", "tag": "local" },
      {
        "type": "tailscale",
        "tag": "ts-dns",
        "endpoint": "ts",
        "accept_default_resolvers": false
      },
      {
        "type": "netbird",
        "tag": "nb-dns",
        "endpoint": "nb",
        "accept_default_resolvers": false,
        "accept_search_domain": false
      }
    ],
    "rules": [
      { "inbound": ["ts", "nb", "wg"], "action": "reject" },
      { "preferred_by": ["nb-dns"], "action": "route", "server": "nb-dns" },
      { "preferred_by": ["ts-dns"], "action": "route", "server": "ts-dns" }
    ],
    "final": "local"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
      "mtu": 1280,
      "auto_route": true,
      "stack": "system"
    }
  ],
  "endpoints": [
    {
      "type": "netbird",
      "tag": "nb",
      "management_url": "https://netbird.company.example",
      "config_path": "netbird/config.json",
      "device_name": "kyujin-iphone-myvpn",
      "setup_key": "<from IT or omit when using SSO>",
      "block_inbound": true,
      "block_lan_access": true,
      "accept_exit_node": false,
      "mtu": 1280
    },
    {
      "type": "tailscale",
      "tag": "ts",
      "state_directory": "tailscale",
      "hostname": "kyujin-iphone-myvpn",
      "accept_routes": true
    },
    {
      "type": "wireguard",
      "tag": "wg",
      "address": ["10.100.0.2/32"],
      "private_key": "<personal-wg-private-key>",
      "mtu": 1280,
      "peers": [
        {
          "address": "wg.personal.example",
          "port": 51820,
          "public_key": "<personal-wg-server-pubkey>",
          "allowed_ips": ["10.1.0.0/16"]
        }
      ]
    }
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "rules": [
      { "inbound": ["ts", "nb", "wg"], "action": "reject", "method": "drop" },
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      {
        "network": "icmp",
        "ip_cidr": ["100.92.0.0/16", "10.200.0.0/16"],
        "action": "reject"
      },
      { "preferred_by": ["nb"], "action": "route", "outbound": "nb" },
      { "preferred_by": ["ts"], "action": "route", "outbound": "ts" },
      { "preferred_by": ["wg"], "action": "route", "outbound": "wg" }
    ],
    "final": "direct",
    "auto_detect_interface": true
  }
}
```

Notes on the example:
- `nb` sets **no `state_path`** (mandatory on iOS, `05-ios-integration.md`).
- In `route.rules`, replace `"100.92.0.0/16", "10.200.0.0/16"` in the Design 1 ICMP reject rule with the actual company NetBird overlay and static routed prefixes (remove that rule if Design 2 is adopted).
- If **D6** is later flipped to `"accept_default_resolvers": true` on `nb-dns`, move `{ "preferred_by": ["ts-dns"], "action": "route", "server": "ts-dns" }` **above** `nb-dns` in `dns.rules` so `*.ts.net` never matches a catch-all `nb-dns`.
- On macOS CLI dev harness, `tun-in` uses `auto_route: true` and runs under `sudo` in a disposable/controlled test setup; `nb` applies `nbnet.SetBoundInterface` to the default physical interface (`02-endpoint.md §2.2`).

## 6. Failure modes

| Failure mode | Routing & isolation behavior |
|---|---|
| **Management unreachable** | `nb` never populates `PreferredAddress` (or holds stale peers if previously synced). `ts` and `wg` continue unaffected because `route.rules` fall through to `ts`, `wg`, and `direct`. Isolation index-0 rules remain active unconditionally. |
| **Login expires** | `nb` stops (`started=false`), `PreferredAddress` for known company ranges fails closed (`"NetBird is not ready yet"`) rather than leaking company RFC 1918 traffic to `direct` (unless user disables `nb` profile). |
| **Network changes** | `auto_detect_interface` + `NWPathMonitor` updates `ts`, `wg`, and `nb` independently; route rules do not depend on physical interface names. |
| **Memory pressure** | Route table and `netipx.IPSet` are compact immutable structures; no per-packet allocation in rule matching. |
| **Netmap changes mid-connection** | Atomic `routeSnapshot` swap updates `PreferredAddress`/`PreferredDomain` for new flows immediately; existing flows are governed by NetBird WireGuard AllowedIPs. |
| **Same IP in `ts` and `nb`** | Non-identical hosts in overlapping `/16` are routed cleanly by per-peer `/32` matching. Identical `/32`s route to `nb` (rule 4 precedes rule 5) and log a `WARN` + UI badge (**D10**). |
