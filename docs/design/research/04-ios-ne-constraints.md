# 04 — iOS Network Extension constraints for a 3-overlay sing-box NE

Scope: running Tailscale (sing-box `protocol/tailscale`, tsnet-derived fork), NetBird (`client/embed`) and plain WireGuard inside one `NEPacketTunnelProvider` built from sing-box libbox (gomobile) and hosted by sing-box-for-apple (SFI).
Research date: 2026-12-06. Local trees: sing-box `v1.15.0-alpha.17`, sing-box-for-apple `dev@09a1dae`, NetBird `main@c6e0765ad` (2026-12-05).

Tags: **VERIFIED** = read in code or primary source. **DOCS** = Apple docs or an Apple DTS forum statement. **INFERRED** = my reasoning, not tested.

---

## 1. Memory limit

### The number
- **50 MiB for packet tunnel on iOS 16 through iOS 26.** Quinn (Apple DTS) measured this table on iOS 16.0: packet tunnel 50, app proxy 15, filter control 50, filter data 50, DNS proxy 15, app push 24 (MiB). In Oct 2025 he said "AFAICT the limits are unchanged on iOS 26". **DOCS**: https://developer.apple.com/forums/thread/73148?page=2
- History: 5–6 MB in early iOS, then 15 MB (iOS 10 to 14; this is the budget Tailscale's 2021 post describes), then 50 MiB from roughly iOS 15. Some iOS 15/16 devices and one iOS 17 report still showed 15 MB. **DOCS (forum, older)**: https://developer.apple.com/forums/thread/728876, https://developer.apple.com/forums/thread/763392
- **Not officially documented.** Quinn says it is not documented, it may change, it may be lower on older devices, you should not hard-code it, and there is no way to raise it. **DOCS**: https://developer.apple.com/forums/thread/73148, https://developer.apple.com/forums/thread/106377
- I found nothing newer than Oct 2025 that says iOS 26.x changed the limit. Treat 50 MiB as current, but unconfirmed for late-2026 releases.

### How to measure
- `os_proc_available_memory()` (iOS 13+) returns the bytes left before jetsam. sing's `common/memory/memory_darwin.go:13` resolves it with `dlsym`, and the sing-box oomkiller "available" policy uses it. **VERIFIED**
- Xcode memory gauge and Instruments (Allocations, VM Tracker) attached to the extension process. Also `footprint` and `vmmap` on a memgraph. Tailscale used footprint, vmmap and dyldinfo. **DOCS**: https://tailscale.com/blog/go-linker (2021)
- A jetsam kill shows up as `JetsamEvent-*.ips` in Settings > Privacy > Analytics, with the reason `per-process-limit`. The provider just disappears, often with no crash log. **DOCS/INFERRED**: https://developer.apple.com/forums/thread/84920?page=2
- sing-box's own OOM report (`experimental/libbox/oom_report.go`) records pprof profiles (allocs, heap, goroutine, …), runtime info, the config, and connections when it is near the limit. This tool is already built in. **VERIFIED**

### Go runtime under the limit
- The limit counts the **whole-process physical footprint**: Go heap, goroutine stacks, the runtime's dirty `__DATA` pages, the binary's dirty pages, and Swift/NE allocations. GOMEMLIMIT governs only the Go-managed part. **DOCS** (Quinn, thread 73148); Tailscale saw most of the footprint was "normal memory allocations requested by the Go runtime".
- Tailscale's techniques: remove per-packet allocations, `debug.SetGCPercent` low, `GOMAXPROCS=1`, and a Go linker change that cut about 1 MB of dirty pclntab relocations (now upstream). **DOCS**: https://tailscale.com/blog/go-linker
- A soft GOMEMLIMIT does **not** cap wireguard-go's buffer pools. The iOS builds cap them with `queueconstants_ios.go`. **DOCS**: wireguard-go PR #69 and Tailscale `wgengine/mem_ios.go`
- Goroutine stacks start at 8 KB and grow. Every peer conn, ICE agent, gRPC stream and relay conn costs several goroutines. **INFERRED**

### What sing-box does (VERIFIED)
- `service/oomkiller/policy.go:14-15`: `DefaultAppleNetworkExtensionMemoryLimit = 50 MiB` and `DefaultAppleNetworkExtensionGCPercent = 50`.
- `experimental/libbox/setup.go:100-111`: on iOS, with the oomkiller enabled and no override, it sets GC percent 50 and `debug.SetMemoryLimit(RuntimeMemoryLimit(50 MiB))`. `RuntimeMemoryLimit` gives the "armed" threshold of limit − 2×5 MiB margin, which is **40 MiB** (`timer.go:28,411`).
- `policy.go:45-47`: under an iOS NE the policy is forced to `network_extension`. `service_darwin.go` also listens to `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` (critical). Under pressure it closes connections and sing-tun's gVisor stack gets a `MemoryPressure` callback (`protocol/tun/inbound.go:503-506`).
- SFI forces `oomKillerEnabled = true` on iOS. On macOS this is a user setting. See `sing-box-for-apple/Library/Network/ExtensionProvider.swift:249-256`.

### Wireguard copies and their caps (VERIFIED)
- sing-box uses `github.com/sagernet/wireguard-go`, with iOS queue defaults Staged 128, Out/In/Handshake 1024, and a global staged limit of 1024 (`device/queueconstants_ios.go`).
- NetBird uses `github.com/netbirdio/wireguard-go`, with `PreallocatedBuffersPerPool = 1024` on iOS. MaxSegmentSize is 1700, so the worst case is about 1024 × ~1.7 KB per pool × 3 pools, roughly 5 MB per device. **INFERRED** arithmetic.
- NetBird also pulls in **upstream `gvisor.dev/gvisor`**, while sing-box uses `sagernet/gvisor`. Combining them links **two gVisor stacks and two wireguard-go copies** into one binary. That costs dirty `__DATA` pages and two independent buffer pools. **VERIFIED** (go.mod lines: sing-box 62/174, NetBird 97/153)
- NetBird's own iOS SDK already pushes the sync response to disk "to keep it out of the constrained process memory" (`client/ios/NetBirdSDK/client.go:219-222`). This persistence path is **not** used via `client/embed`. **VERIFIED**

### Typical RSS
- I found **no published 2024–2026 RSS figures** for tsnet, wireguard-go or sing-box on iOS.
- The only hard data is Tailscale in 2021: 10–13 MB baseline under the 15 MB cap.
- Expected rough ordering for budgeting: plain WG (wireguard-go + gVisor) below sing-box core below tsnet (magicsock, netmap, DERP, LocalBackend). NetBird embed adds gRPC (management + signal), pion ICE/STUN/TURN, a relay client and its own netstack. **INFERRED**. The NetBird embed footprint is the biggest unknown.

---

## 2. Do the NE's own sockets go through its own tunnel?

- **By default, no.** "To prevent VPN loops, standard network connections will go directly, not via your tunnel." This applies only to code running *in the provider process*, and it is enforced by NECP. To opt in explicitly, use `createTCPConnectionThroughTunnel` / `createUDPSessionThroughTunnel` or `NWConnection` with `virtualInterface`. **DOCS**: https://developer.apple.com/forums/thread/724768 (Feb 2023), https://developer.apple.com/forums/thread/711787, https://developer.apple.com/forums/thread/725715 ("A Peek Behind the NECP Curtain")
- **`includeAllNetworks = true` breaks things.**
  - NECP applies stricter loop-prevention rules.
  - Binding to cellular while on Wi-Fi is denied (https://developer.apple.com/forums/thread/756704).
  - In-tunnel networking from the provider stops working entirely (FB16748087, Mar 2025, "Just A Bug™", no ETA; https://developer.apple.com/forums/thread/774225, also https://developer.apple.com/forums/thread/832066).
  - Mullvad still refuses to use it (https://mullvad.net/en/blog/why-we-still-dont-use-includeallnetworks, Mar 2025).
  - sing-tun refuses the `system`/`mixed` stacks when it is set (`sing-tun stack.go:72-78`, `ErrIncludeAllNetworks`). **VERIFIED/DOCS**
- `enforceRoutes` (iOS 14.2+) and `excludeLocalNetworks` change how *other apps'* traffic is matched against routes. I found no evidence they change the provider's own exemption. **INFERRED**
- **How SFI configures these (VERIFIED):**
  - Defaults are `includeAllNetworks=false`, `enforceRoutes=false`, `excludeAPNs=true` and `excludeCellularServices=true`. `excludeLocalNetworks` defaults to **true on iOS** and false on macOS (`Library/Database/SharedPreferences.swift:24-36`).
  - These are applied in `Library/Network/ExtensionProfile.swift:150-165` and passed to Go as `IncludeAllNetworks()` (`ExtensionPlatformInterface.swift:438`).
  - Default on-demand is a `NEOnDemandRuleConnect` with any interface and captive.apple.com as the probe (`ExtensionProfile.swift:122-127`).
- **How sing-box binds on Apple (VERIFIED):**
  - SFI supplies an `NWPathMonitor` default-interface monitor (`ExtensionPlatformInterface.swift:309-343`). It reports `availableInterfaces.first` name and index, plus expensive/constrained.
  - `usePlatformAutoDetectControl()` returns false (`:253`). With `auto_detect_interface`, sing-box dialers append `ProtectFunc`, which does `IP_BOUND_IF`/`IPV6_BOUND_IF` (`sing/common/control/bind_darwin.go:24-26`; `common/dialer/default.go:116-133`).
  - For Tailscale, sing-box deliberately installs an **empty** control under the NE (`protocol/tailscale/system_binding.go:86-91`). The comment there reads: "NEPacketTunnelProvider sockets are excluded from tunnel routes by NECP; the empty override only suppresses tailscale's own default-interface bind, which would select the sing-box utun." Tailscale's netmon is fed by sing-box's interface finder (`system_binding.go:39-71`, `:131-148`, which calls `netMon.Poll()` on change).
- **What this means for NetBird embed (VERIFIED + INFERRED):**
  - Under `GOOS=ios`, NetBird's `client/net` does **no** interface binding. `env_mobile.go` makes `Init()` a no-op with `AdvancedRouting()=true`. `applyBoundIfToSocket` (`net_darwin.go:149`) does run, but `boundIface4/6` are only set by `systemops_darwin.go` (`//go:build darwin && !ios`), so it finds no interface and skips. `dial_ios.go` is plain `net.DialUDP`/`DialTCP`.
  - So NetBird's management gRPC, signal, relay (WS/QUIC), STUN/TURN and ICE UDP sockets are **plain sockets created in the provider process**. NECP exempts them from the tunnel, as long as `includeAllNetworks` is off. They follow the system default route, and the "no custom dialer" problem does not cause a loop.
  - Remaining risks:
    - **(a)** With `includeAllNetworks=true`, behaviour is undefined or buggy for every engine. Require it off, or warn.
    - **(b)** Unbound sockets do not follow sing-box's `default_network_strategy`/`network_type` policy, so they cannot be pinned to Wi-Fi vs cellular.
    - **(c)** On handoff, an unbound UDP socket keeps its old source address until the kernel reselects. Connected TCP (gRPC) dies and must redial (see §3).
    - **(d)** ICE host-candidate gathering enumerates interfaces. NetBird's default `IFaceBlackList` includes `utun`, `wt`, `wg`, `ts`, so the sing-box utun is skipped (`client/internal/profilemanager/config.go:61`).
  - I could not test-compile `client/embed` for `GOOS=ios`: the local disk is full, with 262 MiB free.

---

## 3. Network changes inside the NE

- `NEProvider.defaultPath` is deprecated. The guidance is to use `NWPathMonitor` inside the provider. **DOCS**: https://developer.apple.com/documentation/networkextension/neprovider, https://developer.apple.com/forums/thread/766481
- Sleep/wake: when `disconnectOnSleep=false`, the provider gets `sleep(completionHandler:)`/`wake()`. DTS says wake races with interface bring-up and "pretty much anything is possible". After wake, redials can fail for a while. **DOCS**: https://developer.apple.com/forums/thread/707002, https://developer.apple.com/forums/thread/700588, https://developer.apple.com/forums/thread/95988
- There is no Apple-endorsed handoff recipe. Re-applying `setTunnelNetworkSettings` on every path change is known to disrupt traffic. **DOCS**: https://developer.apple.com/forums/thread/122711
- **sing-box (VERIFIED):** one `NWPathMonitor` drives sing-box's default interface monitor, de-duplicated by path description (`ExtensionPlatformInterface.swift:309-343`). Tailscale's netmon is polled from that via `systemBinding.watch`.
- **NetBird (VERIFIED):**
  - `client/internal/networkmonitor/monitor_mobile.go` (`ios || android`) is a stub that returns "not supported". The darwin route-socket monitor is `darwin && !ios`.
  - Also, `Engine.startNetworkMonitor` returns early when netstack is enabled (`engine.go:2519-2521`), and `client/embed` forces netstack mode (`embed.go:193-196`). So **inside our NE, NetBird gets no network-change signal of its own**.
  - NetBird's iOS SDK solves this with `Client.SetNetworkAvailable(bool)` and `Client.NotifyNetworkChange()` (`client/ios/NetBirdSDK/client.go:233-245`). These feed a `netevents.Manager` that marks mgmt/signal/relay stale, sweeps them, and pauses reconnect loops while offline. The manager is injected with `internal.WithNetEvents`.
  - **`client/embed` exposes none of this** (grep finds no netevents in `client/embed`). Without it, recovery after Wi-Fi↔cellular falls back to gRPC keepalive or stream errors and the ICE/relay reconnect timers, which takes tens of seconds. **INFERRED**
  - Fix options: patch embed to accept `WithNetEvents`/a NetEvents manager, or call `internal.NewConnectClient` directly, and drive it from sing-box's interface-update callback.
- Plain WireGuard (sing-box `wireguard` endpoint) binds through the sing-box dialer and rebinds on interface change. Roaming is native to WireGuard. **INFERRED** from the dialer path.

---

## 4. One VPN slot

- Only **one** `NETunnelProviderManager` (enterprise-class) configuration can be active at a time. Starting B stops A. A Personal VPN (`NEVPNManager`) can coexist, but the enterprise VPN wins on conflicting routes. **DOCS**: https://developer.apple.com/forums/thread/675507, https://developer.apple.com/forums/thread/687862, https://developer.apple.com/forums/thread/130626
- So the official Tailscale, NetBird and WireGuard apps **cannot** run alongside SFI. Combining all three into one NE is the only way to get them together.
- Per-app VPN (`forPerAppVPN()`) needs MDM and is also enterprise-class. It does not help unmanaged users, and its coexistence with Personal VPN was unreliable as of the 2018 reports. **DOCS**: https://support.apple.com/guide/deployment/depae3d361d0
- On-demand: SFI's default rule (Connect, any interface, captive probe) or user rules (`ExtensionProfile.swift:122-139`). With on-demand, the provider can start **before first unlock** or without the app running. That affects keychain accessibility (see §5). **INFERRED**

---

## 5. Login flows

### Tailscale in sing-box (VERIFIED)
- `protocol/tailscale/endpoint.go:403-450` watches IPN notifications. When `AuthURL` changes, it logs it and, if `UsePlatformNotification()` is true, posts a `UNNotification` with `OPEN_URL`. Code: `ExtensionPlatformInterface.swift:594-623`; the `SFI/ApplicationDelegate.swift:33,63` action opens it in the app.
- The app's Tools view shows `authURL` with "Open Auth URL" and a QR code (`ApplicationLibrary/Views/Tools/TailscaleEndpointView.swift:96-109`).
- Commit `6a053ae` ("Add Tailscale reauthentication") adds a "Reauthenticate" button, shown when `backendState == "NeedsLogin"`, the auth URL is empty, and it is not key-auth. It also appears on the peer view. The button calls `CommandClient.TailscaleReauthenticate`, then the daemon RPC, then `Endpoint.Reauthenticate` → `LocalBackend.StartLoginInteractive` (`endpoint.go:604-608`). A fresh AuthURL then flows back the same way.
- Transport: the libbox command server is a unix socket `command.sock` in the App Group base path (`experimental/libbox/command_server.go:146`).
- The **browser login runs entirely in the browser**. The NE only polls control, so no token is handed over.

### NetBird (VERIFIED)
- Flow choice: `auth.NewOAuthFlow` (`client/internal/auth/oauth.go:88-114`) uses device flow only if forced or on headless Linux/FreeBSD. Otherwise it uses **PKCE with a localhost redirect listener** (`pkce_flow.go:99-121`, on configured `RedirectURLs` ports) and falls back to the device flow.
- NetBird iOS SDK, two entry points:
  - `Auth.Login…/LoginInteractive` (`client/ios/NetBirdSDK/login.go:213-359`) runs **in the app**. It calls `URLOpener.Open(verificationURIComplete, userCode)`, waits for the token, and then calls `authClient.Login(ctx, "", jwt)` itself. That registers the WG key with management. After that the extension runs with just the config and private key; no JWT is needed until login expiry.
  - `Client.LoginForMobile()` (`client.go:521-585`) does the same from the **extension**, returns the URL, and finishes in a goroutine (`IsLoginComplete`).
- The public repo shows the official iOS app split into app, `NetbirdNetworkExtension` and `NetbirdKit/NetworkExtensionAdapter`. Its README does not state which side runs the browser. https://github.com/netbirdio/ios-client
- `client/embed.Options` accepts `SetupKey | JWTToken | PrivateKey` (`embed.go:62-68,148-162`). The JWT is only used for the initial `Login` (`embed.go:306`).

### Recommended pattern for our app (INFERRED, with DOCS for the platform pieces)
1. Run OIDC PKCE in the **containing app** with `ASWebAuthenticationSession` and a custom-scheme or universal-link redirect. NetBird's localhost-listener PKCE is fine in-app while foregrounded, but an ASWeb redirect is cleaner. That needs a NetBird IdP client that allows the app redirect URI; otherwise reuse NetBird's device flow, which needs no redirect.
2. Better still, **do the NetBird `Login(jwt)` in the app** (like the official `Auth.Login`). Persist the resulting NetBird config (private key, mgmt URL) to the App Group, and start embed with `PrivateKey`. The NE then never holds an IdP token.
3. If tokens must reach the NE (for refresh on login expiry), store them in a **shared keychain access group** (`keychain-access-groups` on both targets). Use `kSecAttrAccessibleAfterFirstUnlock(ThisDeviceOnly)`, because on-demand can start the NE while locked; `WhenUnlocked` items fail. Do not put refresh tokens in plain App Group files.
4. For macOS system extensions, the app group and keychain differ: the sysex runs as root and cannot use the data-protection keychain. **DOCS**: https://developer.apple.com/forums/thread/133933, https://developer.apple.com/forums/thread/680013. This is irrelevant for the iOS app extension.
5. Surface pending-login state exactly the way Tailscale does: an NE notification with `OPEN_URL` plus a status field on the command server. Reuse that plumbing.

---

## 6. Distribution

- A **free Personal Team cannot sign the Network Extension capability**, so it cannot sideload a packet-tunnel build with Xcode free provisioning. **DOCS**: https://developer.apple.com/forums/thread/825136, https://developer.apple.com/forums/thread/746373, https://developer.apple.com/forums/thread/769825
- **Any paid Apple Developer Program team**, Individual or Organization, can enable `packet-tunnel-provider` on the app and extension App IDs. No special request is needed (unlike content filter or hotspot helper). **DOCS**: https://developer.apple.com/forums/thread/814047, https://developer.apple.com/forums/thread/67613
- With a paid account: dev-signed device builds (1-year profiles, 100 devices per class), TestFlight, Ad Hoc and App Store all work with NE. Both targets need the same App Group, which needs the capability on both App IDs. **DOCS/INFERRED**
- AltStore/SideStore-style re-signing with a free Apple ID cannot grant the NE entitlement. **INFERRED** from the Personal Team limitation.
- SFI's extension entitlements: `networkextension: packet-tunnel-provider`, `networking.multicast`, `wifi-info`, App Group, network client/server and location (`Extension/Extension.entitlements`). The multicast entitlement *does* require an Apple request. If you fork, drop it unless needed. **VERIFIED/DOCS**

---

## 7. Address space

- Tailscale: IPv4 is from 100.64.0.0/10, IPv6 is fd7a:115c:a1e0::/48. 100.100.100.100 is MagicDNS. `ipPool` nodeAttrs (beta) can restrict the pool to a subset of the CGNAT range for **new** nodes, and admins can re-address single nodes. 100.100.0.0/24, 100.100.100.0/24 and 100.115.92.0/23 are reserved. **DOCS**: https://tailscale.com/kb/1304/ip-pool
- NetBird: **also 100.64.0.0/10**. Each account gets a random **/16** from it (64 possibilities) plus an IPv6 ULA /64 from a random fd::/48. **VERIFIED**: `management/server/types/network.go:19-60`. Self-hosted admins can change the account network range in settings. **INFERRED** from the management API; verify before relying on it.
- Collision risk:
  - Each NetBird /16 lies inside Tailscale's /10, so every NetBird /16 overlaps Tailscale's space.
  - A specific Tailscale node lands in that /16 with probability ≈ 1/64 per node (Tailscale picks addresses across the /10). With a few dozen Tailscale nodes, a collision with at least one is likely. Exact same-IP collision with a given NetBird peer is rare, but non-zero. **INFERRED**
  - The local tun must carry both self addresses. Two overlays can each give *this device* an address. A duplicate self-address is unlikely, but it must be checked.
- Routing by /32 sets:
  - If each overlay contributes host routes (/32s of its *current peers*) and sing-box route rules match `ip_cidr` per-overlay /32 sets, non-identical addresses route correctly even inside overlapping prefixes. Longest-prefix-match also works in NE route tables.
  - Avoid advertising whole /10 or /16 prefixes for two engines.
  - An **identical** peer IP in both overlays is unresolvable at L3. You must detect it, warn, and pick a priority or drop it. Alternatives: Tailscale `ipPool` to move the tailnet, or a NetBird range change. **INFERRED**
- iOS limits on included routes are undocumented. Very large /32 lists cause `setTunnelNetworkSettings` churn whenever peers change. Prefer a stable covering prefix in the NE settings and do the /32 split in sing-box's router. **INFERRED**

---

## Implications for the design

1. **Memory is the top risk.**
   - Budget against 50 MiB physical footprint (40 MiB Go soft limit already set by libbox) on the oldest supported device.
   - Two gVisor copies, two wireguard-go copies, gRPC, pion and tsnet in one process is likely to be tight.
   - Measure early with sing-box's OOM report and `os_proc_available_memory`.
   - Consider making NetBird and Tailscale mutually optional per profile.
   - Lower NetBird's `PreallocatedBuffersPerPool` and queue sizes.
   - Consider NetBird force-relay or lazy connections to cut ICE agents.
2. **Keep `includeAllNetworks` off** (SFI's default) when NetBird or Tailscale are enabled, and warn in the UI if it is on. Provider-origin sockets rely on the NECP exemption, and NetBird has no custom-dialer hook.
3. **Bridge network-change events into NetBird.** Either patch `client/embed` to accept a `netevents` manager (`SetNetworkAvailable` / `NotifyNetworkChange`), or embed via `internal.ConnectClient` like `NetBirdSDK` does. Drive it from sing-box's existing NWPathMonitor-backed interface monitor. Tailscale already gets `netMon.Poll()`.
4. **Login:**
   - Do NetBird SSO in the app (PKCE with ASWebAuthenticationSession, or device flow) and register with `Login(jwt)` there.
   - Hand the NE only the NetBird config and private key via the App Group, or a refresh token via the shared keychain with AfterFirstUnlock.
   - Reuse the Tailscale AuthURL notification and command-server pattern for "NetBird needs login".
5. **One VPN slot** is the reason to merge all three engines. Document that the official apps must be disabled.
6. **Address overlap is structural.** Both overlays default into 100.64.0.0/10. Route per-peer /32 sets in sing-box, detect identical IPs, and recommend Tailscale `ipPool` or a NetBird range change.
7. Distribution needs a **paid** developer account. Free Personal Team sideloading is impossible.

## Open questions

- Does `client/embed` build and run under `GOOS=ios` via gomobile (cgo, netstack-only paths, `listener_listen_ios.go`)? The test compile was blocked because the disk was full.
- What is the actual RSS of NetBird embed (idle, and with N peers, ICE vs relay) on an older device? How much does linking a second gVisor add to the dirty footprint?
- Can both stacks share one gVisor and one wireguard-go? Would that mean a module replace for `gvisor.dev/gvisor` → `sagernet/gvisor` and API compatibility, or forking NetBird's netstack to use sing-box's?
- Is the 50 MiB limit still unchanged on iOS 26.2+ (late 2026)? Re-measure with `os_proc_available_memory` at provider start.
- Does `enforceRoutes=true` alter the provider-socket NECP exemption? No source found; test on device.
- NetBird login expiration: when the peer session expires, can the NE re-login with a stored refresh token (it needs an IdP token exchange in Go), or must it bounce the user to the app?
- Are NetBird's PKCE `RedirectURLs` (localhost) acceptable on iOS, or does the NetBird IdP client need a custom-scheme redirect registered for ASWebAuthenticationSession?
- What should happen with an identical peer IP across overlays: priority order, or refusing the second engine?
