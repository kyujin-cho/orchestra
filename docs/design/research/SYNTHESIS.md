# Research synthesis: NetBird endpoint for sing-box (iOS multi-overlay)

Written 2026-12-07 after a research pass over five reports (01–05, this folder)
and a few cross-checks in code. It is the brief for the design documents. Where this file and a
report disagree, this file wins: the disagreements were checked in code (see "Reconciled
contradictions"). For everything else, the reports are the evidence; cite them by section
(`01 §4.3`).

Pinned sources:
- sing-box `v1.15.0-alpha.17` (fcb5e9cd7), `~/Projects/sing-box`. This is the version the app uses.
- NetBird `main` c6e0765ad (2026-12-05) at `~/Projects/netbird`. The latest stable is **v0.84.1**,
  and the spike build used v0.84.1.
- App: `~/Projects/sing-box-for-apple` (Kyujin's fork, `dev` branch, 1.15.0-alpha.17).

---

## 1. Headline findings (these change the original plan)

1. **A NetBird fork is required even for Design 1 on iOS** (02 §2.4). Under `GOOS=ios`, embed's
   netstack mode is not honoured:
   - `iface_new_ios.go` always opens a utun fd;
   - `engine.go:2296` calls a method on a nil `NetworkChangeListener`, which panics;
   - the iOS DNS server is built with a nil manager;
   - `upstream_ios.go` binds to a utun that doesn't exist.

   About four small patches fix it. On macOS (`GOOS=darwin`), embed netstack works unpatched, so
   the macOS CLI stays a valid dev harness. "Phase 5 = fork" in the handoff is obsolete: the fork
   starts in Phase 0/1.
2. **sing-box 1.15 no longer uses gVisor** (01 §3, §9.3). TUN and the Tailscale netstack run on
   sing-tun's own Go stack (`tun.Go`), and the libbox Apple tag set has no `with_gvisor`. NetBird
   embed brings `gvisor.dev/gvisor` back as the *only* gVisor in the binary (03 TL;DR). The
   handoff's "two gVisor stacks" is wrong. "Attach to sing-box's gVisor stack" (Design 2) must be
   restated as "become an `adapter.FlowOutbound` / `tun.Port`", which is the L3 mechanism
   WireGuard and Tailscale endpoints use now (01 §3.1).
3. **It compiles for darwin and iOS (real `gomobile bind`), but it doesn't run unmodified** (03):
   - Two module fixes: NetBird's `circl → codeberg.org/cunicu/circl` replace, and a bump of
     `libdns/route53` to v1.6.3.
   - **A protobuf registry conflict panics at init.** Both projects declare `package daemon;`, and
     both define `daemon.LogLevel`. The workaround is the ldflag `protoregistry.conflictPolicy=warn`;
     the real fix is to rename one proto package.
   - Size: +13.7 MB on the darwin CLI and +17.6 MB on the iOS static lib.
4. **Memory is the main feasibility risk.**
   - The NE limit is 50 MiB (Apple DTS forum posts, iOS 16–26; not officially documented).
   - libbox already sets a 40 MiB Go soft limit and GC 50% (04 §1).
   - Adding NetBird costs **about +10 MB `phys_footprint` before any NetBird client starts**
     (darwin, measured, 03 §7). About 7.5 MB of that is `gopacket/layers` BSS dirtied at init.
   - Also linked in: a VNC server, an SSH server, Prometheus, the AWS SDK (route53 via
     `encryption`), a second wireguard-go, and a second QUIC stack.
   - The official NetBird iOS SDK survives with `SetGCPercent(5)`, a GC after each peer connects,
     a disk-backed sync store and lowered conntrack limits (02 §6, §9).
   - Footprint reduction (build tags in the fork) is design work, not tuning.
5. **NetBird routing must be done by sing-box** (02 §3.4, 05 §2). In netstack mode NetBird
   installs no OS routes: routes and exit nodes only become WireGuard AllowedIPs, and **embed
   auto-selects an exit node**. sing-box decides what goes to `nb` via `PreferredAddress` /
   `PreferredDomain`.
6. **DNS: forward to NetBird's own in-memory resolver; don't reimplement zones** (02 §4, 05 §3).
   The resolver lives at the overlay's last usable host IP (broadcast−1, e.g. `100.x.255.254:53`
   for a /16) and is reachable through `client.DialContext`. Domain routes (DNS routes / Network
   domain resources) only get AllowedIPs when the query passes through this resolver, so
   forwarding is mandatory, not merely convenient.
7. **No change notifications through embed** (02 §3.2, 04 §3):
   - No netmap or status listener; polling `GetLatestSyncResponse` is the only option.
     `Status()` runs management and STUN/TURN probes, so poll it sparingly.
   - No network-change input either. NetBird's network monitor is off in netstack mode, and
     embed doesn't expose the iOS SDK's `SetNetworkAvailable` / `NotifyNetworkChange`.
   - Both need fork patches, or the endpoint must restart the client on path changes.
8. **Posture and identity.** On iOS, embed reports `OS="sysName"`, `OSVersion="swVersion"` and
   `NetbirdVersion="development"` (02 §8, 05 §6):
   - `development` fails NBVersion posture checks.
   - Honest values need fork hooks: the iOS OS ctx keys, plus a version like
     `0.84.1-<forkname>`. Management strips the suffix for checks. IT must agree.
9. **Licensing** (05 §8). sing-box is GPLv3 **plus an extra clause forbidding use of the
   "sing-box" name**, so the fork must be renamed. Every TestFlight build must ship GPLv3 source
   and NetBird's BSD-3 notice. embed's graph pulls only BSD-3 NetBird code (no AGPL management).

## 2. The original assumptions, rechecked

| Handoff §2.4 assumption | Status | Evidence |
|---|---|---|
| NetBird go.mod has replaces that must be copied | **Partly true.** v0.84.1/main have 3 replaces (circl, easyjson, wails). Only **circl** is needed for embed. The wireguard and pion/ice replaces **no longer exist**: NetBird imports `github.com/netbirdio/wireguard-go` and `netbirdio/ice/v4` directly. | 03 §4.3; verified in go.mod at c6e0765ad |
| Shared modules conflict | **Mild.** circl replace + route53 bump. No path collisions (all SagerNet forks use renamed paths). Runtime proto-name conflict (new finding). | 03 §5 |
| NE memory ≈ 50 MB | **True** (50 MiB, DTS confirmations, not in official docs) | 04 §1 |
| NE sockets bypass own tunnel | **True with `includeAllNetworks` off** (SFI default). NECP exempts provider sockets; sing-box relies on it (`system_binding.go:87-93`). With includeAllNetworks on, in-tunnel networking from the provider breaks (FB16748087). | 01 §9.2, 04 §2 |
| NetBird network monitor / ICE work in NE | **No network-change input in netstack mode.** ICE interface filtering is disabled on iOS (`stdnet/filter.go:19`), so the sing-box utun address may be advertised as a host candidate (untested). | 02 §7, 04 §3 |
| `preferred_by` exists for route rules | **True**, in both route rules (endpoint tags → `OutboundWithPreferredRoutes`) and DNS rules (DNS-server tags → `DNSTransportWithPreferredDomain`) | 01 §4.1 |
| Build tags / libbox entry | `cmd/internal/build_libbox/main.go`; add `with_netbird` to `sharedTags`/`darwinTags` (`:66-69`). Go 1.26.11 min; CI uses 1.27.4 + an iOS GOROOT patch. | 01 §6, 03 §2 |
| License GPLv3 + name clause | **True**: rename required | 05 §8 |

## 3. Reconciled contradictions (checked in code)

- **Network-map format.** 05 §1 says the client doesn't advertise component network maps; 02 §3.1
  says it does by default. **02 is right.** The capability list (`peerCapabilities`) doesn't
  include it, but `syncMessageVersion()` sends `HighestSyncMessageVersion = ComponentNetworkMap`
  (`shared/management/client/grpc.go:1108-1113`, `shared/management/grpc/sync_message_versions.go:16`).
  When the server honours it, `SyncResponse.NetworkMap` is empty and the data is in
  `NetworkMapEnvelope`, decoded by `nbnetworkmap.EnvelopeToNetworkMap` (`client/internal/engine.go:1062-1090`).
  `GetLatestSyncResponse` returns the **raw stored** response (embed enables persistence,
  `embed.go:314`). The endpoint must decode the envelope itself (if the decoder is importable from
  outside, which is unverified), or the fork must expose the decoded `NetworkMap`. Prefer the fork
  accessor.
- **Resolver address.** "Last IP" (02) and "second-to-last IP" (05) mean the same thing:
  `GetLastIPFromNetwork(prefix, 1)` = broadcast − 1 (`client/internal/dns/service_memory.go:30`,
  `client/net/net.go:10-33`).
- **gVisor.** 04 assumed "two gVisor copies". 01 and 03 show that libbox Apple builds link no
  sing-box gVisor, so NetBird's is the only one. Don't enable `with_gvisor` (it would link both).
- **Design 2 target.** 02 describes Design 2 as attaching to "sing-box's gVisor link endpoint".
  That's obsolete. The attach point is `adapter.FlowOutbound` + `tun.Port`
  (`PortAddresses / PortMTU / AttachReturn / DetachReturn / WritePackets`, 01 §3.1), mirroring
  `protocol/wireguard/endpoint.go:202-256` and `protocol/tailscale/port.go`.

## 4. Design decisions to be written up (recommendation + who decides)

| # | Decision | Recommendation | Owner |
|---|---|---|---|
| D1 | Design 1 (embed, L4) vs Design 2 (injected `tun.Device` as a `FlowOutbound`) | **Staged.** Build Design 1 first on the macOS CLI, where no fork is needed, to validate control plane, routing set, DNS and isolation. Then decide for iOS using measured memory. A fork is mandatory on iOS anyway, and Design 2 could drop NetBird's netstack (gVisor) from the data path, give real ICMP and remove double L4 termination. Its cost is about one new device type plus a FlowOutbound port (02 §2.5). Write as an ADR with both options and a measurable decision gate. | Kyujin |
| D2 | Proto `daemon` package conflict | Rename NetBird's `client/proto` package in the fork, since we carry a fork anyway. This keeps sing-box's `/daemon.StartedService/*` gRPC paths that the Swift app calls. The ldflag workaround stays dev-only. | Kyujin (recommend fork-side) |
| D3 | Fork strategy for NetBird | One long-lived fork branch rebased on NetBird tags. The patch set is kept small and listed (iOS netstack guards; proto rename; OS ctx keys / version hook; netevents hook; decoded netmap / status listener accessor; footprint build tags; later the Design 2 device). Each patch is upstreamable where possible (iOS netstack support and build tags are plausibly welcome upstream). | Kyujin |
| D4 | Footprint reduction | Build tags in the fork to drop `util/capture`/gopacket, the VNC server, the SSH server, metrics/prometheus, and `encryption`→route53/aws-sdk from the client graph; measure `phys_footprint` after each. GC policy: keep libbox's soft limit and add a NetBird-friendly GC trigger after peer connect (as the SDK does). | Kyujin (data-driven) |
| D5 | Exit nodes | Off by default. Never let embed's auto-selected exit node become implicit. Expose it as an explicit toggle + explicit route rule. | Kyujin |
| D6 | NetBird "primary nameserver" (route-all DNS) | 05 recommends on by default to match the official client. But on a multi-overlay phone it would send *all* DNS (personal included) to the company resolver. **Present both; recommend off by default for this personal multi-overlay device, documented to IT**, with company match domains and zones still honoured. | Kyujin + IT |
| D7 | Reported version / OS | Real OS name and version via fork hook. Version = vendored NetBird version + `-<forkname>` suffix (never plain official, never spoofed UI agent). Hostname self-identifying. | IT sign-off |
| D8 | Auth | Setup key for dev/test (never expires). SSO via PKCE (ASWebAuthenticationSession) or device flow **in the containing app**, registering with the JWT there; the NE only needs config + WireGuard key from the App Group. SSO peers expire (24 h default): surface a re-login via the same notification path Tailscale's AuthURL uses. Check whether the company IdP client allows a localhost redirect on iOS. | Kyujin + IT |
| D9 | Fork name and distribution | Rename (GPL name clause); ship source for each TestFlight build; personal-only first. | Kyujin |
| D10 | Same-IP collision ts vs nb | Both live in 100.64.0.0/10 (NetBird picks a random /16 per account). Rely on longest-prefix (TS per-peer /32 beats NB /16); detect identical /32s at netmap update and log a warning; NetBird wins for exact duplicates per the handoff; document remedies (Tailscale `ipPool`, NetBird range change). | Kyujin |

## 5. Design content each document must cover (facts to carry forward)

**Endpoint (sing-box side)** (01 §1, §2, §9; 02 §1, §3):
- Embed `endpoint.Adapter`. `Network() = [tcp, udp]` for Design 1. There is no `Close()`;
  register cleanup on the scope in `Start`.
- Stages: Initialize builds options and the state dir. PostStart runs `client.Start`
  **asynchronously** with its own retry loop: `taskmonitor` only warns (`common/taskmonitor/monitor.go:23-27`),
  and `Start` can block 10–40 s on the dial plus up to 2 min of login backoff. Expired login is
  a permanent failure with no callback.
- `DialContext`: resolve domains via the DNS router, then `N.DialSerial`, as TS does at
  `endpoint.go:780-786`.
- `ListenPacket` / `ListenPacketWithDestination` wrap `ListenUDP`. `ListenTCP`/`ListenUDP` bind
  the IPv4 overlay only.
- Reject `detour` / `bind_interface` dialer options at construction: embed can't honour them.
- Process-global side effects of embed: env vars, logrus, wireguard-go knobs, `nbnet` bound
  interface. That means **at most one netbird endpoint per process**; enforce it.
- `nbnet.SetBoundInterface` + `wgbackend.ControlFns` can pin most NetBird sockets with
  `IP_BOUND_IF`. Relay-QUIC is not covered. Normally this isn't needed on iOS (NECP), but it
  matters on the macOS harness with auto_route.
- `IdentityForIP` exists for inbound attribution if inbound is ever enabled.

**Preferred set / sync** (05 §2.7; 02 §3):
- `PreferredAddress` set =
  - v4 (+v6) overlay prefix from `PeerConfig.address`;
  - selected static routes (minus routes this peer serves, minus unselected exit nodes, nothing
    if DisableClientRoutes);
  - a **dynamic** domain-route IP set.
- The dynamic set can be fed by the `netbird` DNS transport observing answers it forwarded for
  routed domains. This works because we forward through NetBird's resolver, so we see the
  answers.
- `PreferredDomain` = peer zone + custom zones + match-domain NS domains + DNS-route domains
  (incl. wildcards).
- Never insert `192.0.2.0/32`, the placeholder Network of a domain route.
- Rebuild atomically on each sync change. Decode the envelope (§3).

**DNS server type `netbird`** (01 §5; 02 §4; 05 §3):
- Model on `protocol/openconnect/dns_transport.go`, not on the TS transport, which uses
  fork-only hooks.
- Implement `DNSTransportWithPreferredDomain`.
- Forward via `client.DialContext("udp", lastIP:53)` with TCP fallback on truncation.
- Netstack mode has no root fallback for unmatched names, so only send NetBird names.

**Routing and isolation** (01 §4.2–4.3):
- Endpoint ingress carries `metadata.Inbound = <endpoint tag>` on the L4, L3 and DNS paths.
- Index 0 of route rules: `{"inbound":["ts","nb","wg"],"action":"reject","method":"drop"}`.
- Index 0 of DNS rules: `{"inbound":["ts","nb","wg"],"action":"reject"}`.
- Isolation must come before `sniff`, `hijack-dns` and any `ip_cidr→endpoint` rule.
- Known gap: packets addressed to an endpoint's own overlay IP go through `JudgeHostFlow` to the
  host TUN without rule evaluation. They reach only the phone, never another overlay, so this is
  acceptable, but document it.
- ICMP lie: with a pure-L4 `nb`, sing-tun answers echo locally, so ping always "succeeds". Ship
  `{"network":"icmp","ip_cidr":[<nb ranges>],"action":"reject"}`, not `method: reply`.
  (embed can do `ping4`/`ping6` via `Dial`, so an ICMP proxy is an optional extension.)
- Endpoint control-plane traffic doesn't pass through route rules, so isolation rules neither
  block nor need to allow it.

**iOS integration** (04; 01 §2.7, §8):
- App Group paths for `config_path`. **Never pass `StatePath` on iOS**: it uses an empty mobile
  state path (02 §2.4 item 6).
- Keep `includeAllNetworks` off; warn in the UI if it's on.
- Bridge sing-box's NWPathMonitor-backed interface monitor (`InterfaceUpdated`) into the fork's
  netevents hook.
- Login UI: mirror `adapter/tailscale.go`, the `daemon/started_service.go:1573-1783` RPCs and the
  `experimental/libbox/command_client.go` wrappers; the existing RPCs check `Type()=="tailscale"`.
  Reuse `SendNotification` with `OpenURL` for "NetBird needs login".
- Refresh tokens, if any, go in a shared keychain with AfterFirstUnlock (on-demand can start the
  NE while the phone is locked).
- A paid developer account is required for NE.
- Open item: a Swift/Go platform method-name mismatch, `usePlatformAutoDetectControl` vs
  `UsePlatformAutoDetectInterfaceControl` (01 open Q1). Harmless today, but check the generated
  `Libbox.h`.

**Build** (03 §8 has the exact diff):
- Add `include/netbird.go` / `include/netbird_stub.go` behind `with_netbird`.
- go.mod: circl replace, route53 v1.6.3, NetBird pinned to a fork tag.
- `go mod tidy` is not clean (test-only graph, `cloud.google.com/go/compute/metadata` ambiguous
  import). Acceptable for a personal fork; document it.
- Check that the global circl replace doesn't break sing-box protocols on non-Apple tag sets.

**Test environment** (05 §7; handoff §7):
- Self-hosted NetBird via the `getting-started.sh` single `netbirdio/netbird-server` container
  (management + signal + relay + STUN, embedded IdP, dashboard, Traefik; needs TCP 443,
  UDP 3478 and a public domain).
- Headscale in Docker with its v4 prefix set deliberately to create and to avoid collisions.
- Unit fixtures: a recorded SyncResponse, both legacy and envelope forms, keys redacted.
- An isolation test proving ts→nb, nb→ts, wg→ts are rejected (L4, L3 and DNS paths) and that
  host-flow behaviour is as documented.
- A memory test reading `phys_footprint` at idle, with NetBird up, and with N peers.

## 6. Open questions to carry into the docs (not answered by research)

1. Is `nbnetworkmap.EnvelopeToNetworkMap` importable from outside the NetBird module (not under
   `internal/`)? If not, the fork exposes the decoded map.
2. Real NE memory with all three overlays on an older iPhone. This needs Phase 3 measurement, and
   it is the D1 gate.
3. Does ICE on iOS advertise the sing-box utun address as a host candidate (filter disabled on iOS)?
4. Does `enforceRoutes` / `includeAllNetworks` change the provider-socket NECP exemption? Needs a
   device test.
5. Company deployment facts: Cloud or self-hosted, plan (peer approval), IdP and redirect
   constraints, `RoutingPeerDnsResolutionEnabled`, primary NS configured, posture checks in use,
   login expiration setting. This is the IT questionnaire.
6. Does the global circl replace affect sing-box protocols in non-Apple builds?
7. Behaviour of NetBird's netstack resolver for unmatched names without a primary NS
   (NXDOMAIN vs SERVFAIL).
8. Proto diff between v0.84.1 and c6e0765ad before pinning the fork base.
