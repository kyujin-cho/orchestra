# Review Notes

Summary: This note records inconsistencies found across the five research reports, every technical fact independently verified in the read-only source trees during design authoring (with exact citations), and the concrete decisions and questions waiting for Kyujin's input before Phase 0 implementation starts.

Status: Draft (2026-12-07)

## 1. Inconsistencies or nuances found in the research reports

1. **iOS ICE interface blacklist (`research/04 §2 (d)` vs `research/02 §6` and `SYNTHESIS §2`)**:
   - `research/04 §2 (d)` states that NetBird's default `IFaceBlackList` (`utun`, `wt`, `wg`, `ts`) causes sing-box's `utun` to be skipped during ICE gathering.
   - `research/02 §6` and `research/SYNTHESIS §2` contradict this, noting that the blacklist is disabled on iOS.
   - **Verified in code**: `netbird: client/internal/stdnet/filter.go:19` reads `if strings.HasPrefix(iFace, s) && runtime.GOOS != "ios"`. `research/02` and `SYNTHESIS` are right; `research/04 §2 (d)` is wrong. Kept as a Phase 3 on-device verification item (`05-ios-integration.md §3`, `08-test-plan.md §4.3`).
2. **Local NetBird git tags (`research/05` intro vs local repo)**:
   - `research/05` says *"The newest local tag is `v0.84.0-rc.1`; the latest stable is v0.84.1."*
   - **Verified via `git tag -l 'v0.84*'`**: `v0.84.0` and `v0.84.1` are both present locally in `NetBird checkout`, allowing a direct proto diff against `HEAD` (`c6e0765ad`).
3. **Scope of `gopacket/layers` pruning (`research/SYNTHESIS §4 D4` vs `research/03 §7`)**:
   - `research/SYNTHESIS §4 D4` summarizes pruning `util/capture/gopacket` via build tags.
   - **Verified in code**: `github.com/google/gopacket/layers` (the ~7.45 MB dirty BSS culprit) is imported by **10 non-test files**, not only `util/capture/text.go`, including `client/firewall/uspfilter/{filter,nat,peer_index,tracer}.go`, `client/firewall/uspfilter/conntrack/icmp.go`, `client/iface/wgproxy/{loopback/wrapper,udp/rawsocket}.go`, and `client/internal/dns/{response_writer,service_memory}.go`. Simply build-tagging out `util/capture` will **not** reclaim the 7.45 MB BSS; `01-netbird-fork.md` and `adr/0004-netbird-fork-strategy.md` call this out explicitly as its own work item.
4. **Desktop (`GOOS=darwin`) netstack DNS upstream bug (`research/02 §4.1`)**:
   - `research/02 §2.4` focuses on patching `upstream_ios.go` for iOS netstack mode, while `research/02 §4.1` notes that `upstream_general.go:39-54` only uses netstack on `GOOS=js`.
   - **Verified in code**: `netbird: client/internal/dns/upstream_general.go:40-48` confirms any NS group whose servers live inside the overlay or behind a routing peer fails on the macOS CLI dev harness too. Added `upstream_general.go` to Fork Patch 1 (`01-netbird-fork.md §3`) so Phase 2 testing works cleanly on macOS.
5. **Reconciled items from `research/SYNTHESIS §3`** (all carried forward consistently across `docs/`):
   - No "two gVisor stacks" (sing-box Apple builds link zero gVisor; `research/04 §1` had an outdated reference).
   - Design 2 targets `adapter.FlowOutbound` + `tun.Port` (not "sing-box's gVisor link endpoint" as phrased in `research/00` / `research/02`).
   - `NetworkMapEnvelope` IS requested by default (`HighestSyncMessageVersion = ComponentNetworkMap`), contradicting `research/05 §1.1`.
   - Resolver IP "last usable IP" (`GetLastIPFromNetwork(prefix, 1)` = `broadcast - 1`) reconciled across `02` and `05`.

## 2. Direct source verifications made during design authoring

All checks were strictly read-only across `NetBird checkout`, `sing-box checkout`, and `sing-box-for-apple checkout`:

| Topic | Source citation | Verified finding |
|---|---|---|
| SYNTHESIS §6 #1 (`EnvelopeToNetworkMap` importability) | `netbird: shared/management/networkmap/envelope.go:1-120` | Exported in `shared/management/networkmap` (not `internal/`), importing only `shared/management/proto` and `shared/management/types`. Importable from outside NetBird, though Fork Patch 5 exposing the already-decoded map avoids duplicate decode work. |
| SYNTHESIS §6 #7 (netstack DNS unmatched name rcode) | `netbird: client/internal/dns/handler_chain.go:263-270` | When no handler matches (and no Primary NS / fallback handler is registered), `HandlerChain.dispatch` writes **`dns.RcodeRefused` (`REFUSED`)**, neither `NXDOMAIN` nor `SERVFAIL`. |
| SYNTHESIS §6 #8 (proto diff `v0.84.1..c6e0765ad`) | `git -C netbird diff v0.84.1 HEAD -- 'shared/management/proto/*.proto' 'shared/signal/proto/*.proto' 'client/proto/*.proto'` | Zero diff in `management.proto` and `signalexchange.proto`. Only `client/proto/daemon.proto` (+`force_relay`, +`clientRoutesDisabled`, +`RunningConfig`) and `proxy_service.proto` (+`certificate_issued_at`) changed. |
| Proto conflict declaration | `netbird: client/proto/daemon.proto:9`; `sing-box: daemon/started_service.proto:3,79` | Both declare `package daemon;` and define `enum LogLevel`. |
| iOS netstack crash points | `netbird: client/iface/iface_new_ios.go:12-21`; `client/internal/engine.go:2283-2346`; `client/internal/dns/upstream_ios.go:73-94` | Confirmed all four iOS netstack blockers and exact line numbers. |
| Desktop netstack DNS upstream path | `netbird: client/internal/dns/upstream_general.go:39-54` | Confirmed `ExchangeWithNetstack` is gated behind `runtime.GOOS == "js"` only. |
| `gopacket/layers` non-test importers | `git -C netbird grep -n "gopacket/layers" client/ util/ shared/` | Confirmed 10 non-test files across `uspfilter`, `conntrack`, `wgproxy`, `dns`, and `util/capture`. |
| `encryption` / VNC / SSH server import edges | `netbird: encryption/route53.go:13`; `client/internal/engine_ssh.go:16`; `client/internal/engine_vnc*.go` | Confirmed `route53.go`/`letsencrypt.go`, `engine_ssh.go`, and `engine_vnc*.go` are clean, narrow build-tag seams for `nb_omit_acme`, `nb_omit_ssh`, and `nb_omit_vnc`. |
| OpenConnect DNS transport template | `sing-box: protocol/openconnect/dns_transport.go:27-117` | Confirmed exact `StartStateInitialize` endpoint-binding, single-DNS-server guard, and `scope.Add` teardown pattern. |
| WireGuard `FlowOutbound` / `tun.Port` contract | `sing-box: protocol/wireguard/endpoint.go:202-256` | Confirmed exact signatures (`PreMatchFlow`, `PortAddresses`, `PortMTU`, `AttachReturn`, `DetachReturn`, `JudgeFlow`, `WritePackets`) and `JudgeHostFlow` bypass at lines 227-234. |
| Swift/Go `AutoDetect` method-name mismatch (`research/01` Open Q1) | `sing-box: experimental/libbox/platform.go:7-8`, `service.go:45-46`; `sing-box-for-apple: Library/Network/ExtensionPlatformInterface.swift:13,253-257` | Confirmed Swift defines `usePlatformAutoDetectControl()` / `autoDetectControl(_:)` while Go declares `UsePlatformAutoDetectInterfaceControl()` / `AutoDetectInterfaceControl(int32)`. Check generated `Libbox.h` on first `gomobile bind` in Phase 3. |

## 3. Questions for Kyujin before starting Phase 0

1. **Fork name and bundle ID (D9)**: What name and reverse-DNS bundle ID do you want to use for the renamed sing-box/app fork (neither "sing-box"/"SFI" nor "NetBird")? This name also feeds the D7 version suffix (`0.84.1-<forkname>`).
2. **Fork hosting**: Should the three forks (`netbird`, `sing-box`, `sing-box-for-apple` shell) live as private or public GitHub repos under your account? (Note: if anyone other than you receives a TestFlight build, GPLv3 requires Corresponding Source access for that build.)
3. **Rosenpass on company NetBird**: Does your company NetBird deployment use Rosenpass (`EnableRosenpass`)? If not, adding `nb_omit_rosenpass` in Phase 0 immediately eliminates the global `cloudflare/circl -> codeberg.org/cunicu/circl` replace as well as 13 `circl` packages.
4. **IT engagement timing (D6, D7, D8)**: Can you send the IT questionnaire (`06-auth-identity-and-policy.md §4.1`) during Phase 1 so we know early whether IT requires Primary NS (`D6`), prefers `0.84.1-<forkname>` vs `"development"` (`D7`), and allows localhost PKCE or Device Authorization Flow (`D8`)?
5. **Confirm Proposed decisions D1–D10**: Please review the decision index in `09-roadmap.md §2` and confirm (or adjust) the proposed recommendations for D1–D5, D9, and D10 (and D6/D7/D8 pending IT).
6. **Test hardware**: Do you have an older/tighter-RAM iPhone available for Phase 3 memory testing alongside your daily iPhone, and a small Linux VM with a public domain for the Phase 1–2 self-hosted NetBird + Headscale lab?
