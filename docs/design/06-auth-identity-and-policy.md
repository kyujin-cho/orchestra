# 06 — Authentication, Identity, and Corporate Policy

Summary: This document specifies **Decision D8** (setup key vs SSO authentication and in-app iOS login architecture), session expiry handling, how reported identity and posture checks ([ADR 0005](adr/0005-reported-identity.md)) interact with company management, and the IT questionnaire and sign-off checklist required before connecting to the production corporate NetBird network.

Status: Draft (2026-12-07)

## 1. Decision D8: Authentication mode and SSO flow

Decision: **D8** (Owner: Kyujin + IT; Status: **Accepted by owner** (2026-12-07); IT confirms compatibility in #8)

### Context

NetBird supports two peer registration mechanisms (`research/02 §5.1`, `research/05 §6`):
- **Setup keys** (UUID): used once at registration; later starts authenticate with the persisted WireGuard private key alone. Setup-key peers are **exempt from login expiration** (`netbird: management/server/peer/peer.go:516-530`). Recommended by NetBird for headless/test peers (`research/05 §6`).
- **SSO (OIDC JWT)**: binds the peer to a corporate `UserID` and applies the user's auto-groups. Subject to **login expiration** (24 h account default, configurable) and **inactivity expiration** (`research/05 §6`). NetBird discovers the IdP flow from management via `GetPKCEAuthorizationFlow` (default: S256 PKCE with a localhost redirect listener on management-configured `RedirectURLs` ports) or `GetDeviceAuthorizationFlow` (RFC 8628 device code, fallback) (`research/02 §5.1`).
- Management decides whether the client sends the **ID token** (`UseIDToken == true`) or **access token**, and enforces the expected `aud` claim (`netbird: client/internal/auth/oauth.go:81-86`, `pkce_flow.go:323-331`).
- **JWTs are single-use and not persisted** (`research/02 §5.2, §5.4`). Only the WireGuard private key and `config.json` persist across NE restarts. NetBird has **no refresh-token flow** for silent session renewal (`research/02 §5.4`).

### Options considered

- **Option D8-A: Setup keys for dev/test; in-app SSO (PKCE or device flow) registering with `Login(jwt)` in the containing app for company production (recommended).**
  - Dev/test (Phase 1–3 lab): use a reusable/ephemeral setup key against self-hosted NetBird (never expires, zero UI friction).
  - Company production (Phase 4): run OIDC login in the **containing iOS app** (mirroring NetBird's official `client/ios/NetBirdSDK/login.go:213-359`, `research/04 §5`, `research/02 §5.2`):
    1. First registration: containing app calls management's `GetPKCEAuthorizationFlow` / `GetDeviceAuthorizationFlow` (via a lightweight libbox helper wrapping `client/internal/auth`), opens `ASWebAuthenticationSession` (or Safari/device code UI), obtains the token selected by `TokenInfo.GetTokenToUse()`, and calls `authClient.Login(ctx, "", jwt)` directly in the app, writing the registered WG private key and `config.json` to the App Group container (`<AppGroup>/netbird/config.json`).
    2. The NE starts `embed.Client` with only `ConfigPath` (persisted WG key) and **never holds an IdP token**.
    3. Re-authentication after expiry: containing app runs the same OIDC flow and either calls `NetBirdSubmitJWT` over `command.sock` (which calls `ExtendAuthSession(ctx, jwt)` via Fork Patch 5, or restarts `embed.Client` with `JWTToken`) or calls `authClient.Login(ctx, "", jwt)` directly and notifies the NE to reconnect.
- **Option D8-B: Run OAuth flow inside the NE (mirroring `Client.LoginForMobile()`).**
  - Works (`research/02 §5.2`), but puts an HTTP loopback listener and OIDC polling goroutines inside the memory-constrained 50 MiB NE and complicates `ASWebAuthenticationSession` handoff.
- **Option D8-C: Ask IT for a long-lived setup key for the phone.**
  - Simplest technically (no 24 h expiry), **if** IT policy allows a user-owned phone to register via setup key instead of user-linked SSO. Many corporate policies forbid setup keys for employee phones because they bypass user-bound MFA and login expiry.

### Recommendation

> **Owner decision (2026-12-07): support both modes.** Setup-key registration and in-app SSO (`Login(jwt)`, PKCE or device flow) are both first-class, selectable per profile in the app, for lab and company use alike. Which mode the company network uses is IT's answer in #8.

**Option D8-A (setup key for dev/test; in-app SSO + `Login(jwt)` for company production, falling back to Option D8-C only if IT explicitly prefers a setup key)** (`research/SYNTHESIS §4 D8`).

**IdP redirect constraint to check with IT (`research/SYNTHESIS §4 D8`, `research/04 §5`):**
- `ASWebAuthenticationSession` supports custom URL schemes and universal links, while NetBird's standard PKCE flow binds a `http://localhost:<port>` callback from management's `RedirectURLs`.
- On iOS, verify whether the company's NetBird IdP client accepts a localhost redirect while the containing app is foregrounded (with `SFSafariViewController` / `ASWebAuthenticationSession`), or whether the company supports **Device Authorization Flow** (which needs no redirect URI at all).

## 2. Login and expiry sequence

```mermaid
sequenceDiagram
    participant User
    participant App as Containing App (Swift)
    participant IdP as Company IdP (OIDC)
    participant NE as PacketTunnel NE (libbox)
    participant Mgmt as Company NetBird Mgmt

    Note over NE,Mgmt: Normal operation -> SSO session expires (e.g., 24h)
    Mgmt-->>NE: Sync / Login returns PermissionDenied ("peer login has expired")
    NE->>NE: embed ConnectClient stops (StatusNeedsLogin), started=false
    NE->>NE: Keep last PreferredDomain (fail closed, no DNS leak)
    NE->>User: SendNotification("NetBird login expired", OpenURL -> app://netbird/login)
    User->>App: Taps notification (or opens NetBird status view)
    App->>Mgmt: GetPKCEAuthorizationFlow / GetDeviceAuthorizationFlow
    App->>IdP: Open ASWebAuthenticationSession (PKCE) or show Device Code
    User->>IdP: Authenticates (MFA)
    IdP-->>App: OIDC tokens -> select GetTokenToUse() (ID or Access token)
    alt NE is running and Fork Patch 5 ExtendAuthSession available
        App->>NE: command.sock NetBirdSubmitJWT(jwt)
        NE->>Mgmt: ExtendAuthSession(jwt) or restart embed.Client with JWTToken
    else First registration or NE stopped
        App->>Mgmt: authClient.Login(ctx, "", jwt) -> writes App Group config.json
        App->>NE: Trigger reconnect / start tunnel
    end
    Mgmt-->>NE: Login OK + fresh SyncResponse (new sessionExpiresAt)
    NE->>NE: started=true, rebuild Preferred* sets
    NE-->>App: SubscribeNetBirdStatus -> State="Connected"
```

### Advance expiry warning

Management includes `SyncResponse.sessionExpiresAt` (3-state: unset = keep, zero = no expiry, timestamp = deadline) (`research/05 §1.1, §6`). `NetBirdEndpointStatus` exposes `SessionExpiresAt` to the app UI, and the NE can post a gentle local notification (for example, 1 hour before expiry) so Kyujin can renew proactively via `ExtendAuthSession` before active connections drop.

## 3. Reported identity and posture checks

Full decision analysis is in **[ADR 0005](adr/0005-reported-identity.md) (Decision D7)**. Summary of posture-check compatibility on iOS:

| NetBird Posture Check | Input evaluated | Behavior of this client on iOS | Matches official NetBird iOS app? |
|---|---|---|---|
| `NBVersionCheck` | `netbirdVersion` | Passes with `0.84.1-orchestra`: `sanitizeVersion` cuts everything after the first `-` (`netbird v0.84.1: version/compare.go:10-31`), so it is compared as `0.84.1`. **Passes only while the server minimum ≤ the fork's NetBird base**; raising the minimum requires rebasing the fork. `"development"` fails to parse and fails. | Yes (honestly distinct via `-<forkname>`) |
| `OSVersionCheck` | `goOS` + `OSVersion` | Passes via Fork Patch 3 (`UIDevice.current.systemName` / `systemVersion`), **but only if the check has an `Ios` entry**: with none, `checkMinVersion` returns false for `goOS=ios` (`netbird v0.84.1: management/server/posture/os_version.go:83-87`). | Yes |
| `GeoLocationCheck` | Source IP observed by management | Passes (real egress IP; management sockets are NECP-exempt and never proxied through `ts`/`wg`). | Yes |
| `PeerNetworkRangeCheck` | `net.Interfaces()` prefixes + public IP | Reports iOS interface addresses without MACs; note that `net.Interfaces()` inside the NE may include sing-box's `utun` (`research/05 §6`). | Mostly (extra `utun` prefix) |
| `ProcessCheck` | `files[]` | **Always fails on iOS**: management returns `unsupported peer's operating system` for any `goOS` other than linux/darwin/windows (`netbird v0.84.1: management/server/posture/process.go`). Policies covering this device must not include it. | Yes |
| `CertificateCheck` | `certificateProofs` | Not supported on mobile -> fails if policy requires it (`research/05 §6`). | Yes |

**Peer approval (`research/05 §6`):** If the company runs NetBird Cloud Business or Enterprise self-hosted with peer approval enabled, a newly registered peer reaches management (`Login` succeeds) but receives an empty network map (`RequiresApproval` gates sync) until an admin approves it. Surface `PendingApproval` / empty-peer state cleanly in `NetBirdEndpointStatus` rather than retrying in a tight loop.

### Network-owner answers (2026-12-07, orchestra#8)

| Topic | Answer | Design consequence |
|---|---|---|
| Deployment | Self-hosted only | Lab mirrors it (`08-test-plan.md §3`); no Cloud-only features assumed |
| Registration | Both setup key and SSO/OIDC | D8 "support both" stands |
| Login expiration | Follow the server's peer login expiration | Never hard-code 24 h; drive warnings from `sessionExpiresAt` |
| Posture checks | Enforced | Version base must stay ≥ server minimum; OS check needs an iOS entry; no process or certificate check on this device's policies |
| Primary nameserver | Off now, may be added later | D6 off by default stays; the opt-in must remain working and tested |
| Rosenpass | Not enabled | `nb_omit_rosenpass` is safe |
| Version name | Must be posture-compliant | `0.84.1-orchestra` passes (see the table above) |

Still open with the network owner: which checks apply to this device's groups, whether the SSO client allows a localhost PKCE redirect or has device-code flow enabled, `RoutingPeerDnsResolutionEnabled`, and peer approval.

## 4. IT questionnaire and sign-off checklist

Complete this questionnaire with company IT **before** Phase 4 (joining the real company network; `research/SYNTHESIS §6 #5`).

### 4.1 Discovery questions for IT

1. **Deployment type and plan**: Is company NetBird on NetBird Cloud (which tier) or self-hosted (Community vs Enterprise)? Is **peer approval** enabled?
2. **Authentication mode (D8)**:
   - Does the company require user-linked SSO for employee phones, or can a non-expiring setup key be issued?
   - Which IdP is configured (e.g., Okta, Google, Entra ID, Dex, Zitadel)?
   - Does the NetBird OIDC client allow `http://localhost:<port>` redirects on iOS, or is **Device Authorization Flow** enabled?
   - What are the **login expiration** (default 24 h) and **inactivity expiration** intervals?
3. **DNS and routing settings**:
   - Is **`RoutingPeerDnsResolutionEnabled`** enabled on the account (determines `DnsInterceptor` port 22054/5353 vs legacy 1-minute dynamic routes, `research/05 §2.4`)?
   - Is a **Primary nameserver** (`RouteAll`) configured? If yes, does corporate policy require all phone DNS to traverse it, or is **D6 Option A** (company match domains, zones, and domain routes only; personal browsing stays on local DNS) approved?
   - Are any **auto-apply exit nodes** configured (`skipAutoApply == false`), and is keeping exit nodes off by default (**D5**) acceptable?
   - What is the company's NetBird overlay CIDR (so Kyujin can exclude that `/16` from personal Tailscale `ipPool` per **D10**)?
   - Does the company use **Rosenpass** (`EnableRosenpass`)? (If not, `nb_omit_rosenpass` can be enabled if needed for memory.)
4. **Posture checks and identity (D7)**:
   - Which posture checks are attached to employee policies (`NBVersionCheck`, `OSVersionCheck`, `GeoLocationCheck`, `PeerNetworkRangeCheck`, `ProcessCheck`, `CertificateCheck`)?
   - Is reporting `netbirdVersion = "0.84.1-<forkname>"` with empty `uiVersion` and self-identifying `DeviceName` (`<user>-iphone-<forkname>`) approved (D7 Option A), or does IT prefer `"development"` with a peer/group exemption (D7 Option B)?

### 4.2 Security assurances to present to IT

- Built directly from NetBird's official open-source `github.com/netbirdio/netbird/client/embed` engine (BSD-3-Clause), with a small audited patch set (`01-netbird-fork.md`).
- Runs with **`BlockInbound = true`** and **`DisableServerRoutes = true`** (visible in `Flags` on the NetBird admin dashboard), so the phone never acts as a routing peer, exit node, SSH server, or VNC server.
- Enforces **strict cross-overlay isolation** via index-0 reject rules in both route and DNS tables (`04-routing-and-isolation.md`), verified by automated L4/L3/DNS isolation tests (`08-test-plan.md`): no personal Tailscale or WireGuard peer can reach company resources or resolve company DNS.
- Never spoofs official NetBird UI identifiers (`uiVersion` stays empty; hostname and version suffix identify the custom client honestly).
- No third-party cloud relay or off-device proxy is involved; all company traffic flows strictly between the iPhone and company NetBird management, signal, relay, and peers.

### 4.3 Sign-off checklist (Phase 4 gate)

- [ ] IT answers all discovery questions in Section 4.1.
- [ ] Written IT approval obtained for running the custom embed client on Kyujin's iPhone.
- [ ] Decision **D7** (version string) agreed with IT.
- [ ] Decision **D6** (primary nameserver policy) agreed with IT.
- [ ] Decision **D8** (SSO flow vs setup key) confirmed and tested against the company IdP.
- [ ] Peer approved in NetBird dashboard (if peer approval is enabled).

## 5. Failure modes

| Failure mode | Auth & policy behavior |
|---|---|
| **Management unreachable during SSO** | Containing app displays a clear error on `GetPKCEAuthorizationFlow`; existing `config.json` is not overwritten or corrupted. |
| **Login expires** | NE transitions to `NeedsLogin`, fails closed for company traffic/DNS, and posts `OPEN_URL` notification. Setup-key peers never hit this state. |
| **Setup key accidentally used on an expired SSO peer** | NetBird returns `errSetupKeyOnSSOExpiredPeer` (`research/02 §1.2`); surface explicit UI guidance that SSO re-login is required rather than looping. |
| **Network changes during OAuth callback** | User retries in-app OIDC flow; no NE state is corrupted because `config.json` is updated atomically only after `Login(jwt)` succeeds. |
| **Posture check failure after OS or NetBird update** | Management drops the peer from policy sources (peer stays connected to management, `remotePeers` shrinks). UI shows peer count drop; rebase NetBird fork onto newer release tag if `NBVersionCheck` minimum rose. |
| **Memory pressure during auth** | Because OIDC / `ASWebAuthenticationSession` runs in the containing app (not the 50 MiB NE), login UI never triggers NE jetsam. |
