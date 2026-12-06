# 07 — Build, Dependencies, Licensing, and Release

Summary: This document specifies the exact `go.mod` diff and dependency resolutions verified in the Phase 0 spike (`research/03`), Apple `libbox` build tags and Go toolchain requirements, protobuf conflict handling ([ADR 0002](adr/0002-proto-namespace-conflict.md)), measured binary-size and idle-memory deltas, and **Decision D9** (fork naming, GPLv3 + naming clause, NetBird BSD-3 compliance, and TestFlight release rules).

Status: Draft (2026-12-07)

## 1. Go toolchain and Apple build tags

- **Go version (`research/01 §6.3`, `research/03 §1`)**:
  - `sing-box v1.15.0-alpha.17` `go.mod`: `go 1.26.11` (no `toolchain` line). CI uses Go `1.27.4` with `.github/patch_go_for_ios.sh` (patches GOROOT `internal/cpu` so `ios/arm64` detects AES/SHA).
  - `netbird v0.84.1` `go.mod`: `go 1.26.0`, `toolchain go1.26.10`.
  - Merged module stays at `go 1.26.11`; verified working on local `go1.26.11 darwin/arm64` without toolchain download (`research/03 §1`).
- **`gomobile` (`research/01 §6.3`, `research/03 §1`)**:
  - `Makefile:261-263` installs `github.com/sagernet/gomobile/cmd/{gomobile,gobind}@v0.1.13`, while `go.mod:38` pins `v0.1.12`. Both worked in the spike (`v0.1.12` verified for `gomobile bind -target ios`).
- **Apple build tag set (`sing-box: cmd/internal/build_libbox/main.go:66-69`, `research/03 §2`)**:
  - Existing baseline (`TAGS_APPLE`):
    `with_quic,with_wireguard,with_utls,with_naive_outbound,with_clash_api,with_usbip,with_openvpn,with_openconnect,badlinkname,tfogo_checklinkname0,with_tailscale,ts_omit_logtail,ts_omit_ssh,ts_omit_drive,ts_omit_taildrop,ts_omit_webclient,ts_omit_doctor,ts_omit_capture,ts_omit_kube,ts_omit_aws,ts_omit_synology,ts_omit_bird,with_dhcp,grpcnotrace`
  - **Add for NetBird**:
    `with_netbird,nb_omit_acme,nb_omit_vnc,nb_omit_ssh,nb_omit_capture,nb_omit_metrics,nb_omit_tpm,nb_omit_socks5` (plus optional `nb_omit_rosenpass` / `nb_omit_relay_quic` per [ADR 0004](adr/0004-netbird-fork-strategy.md)).
  - **Never add `with_gvisor`**: sing-box Apple builds link zero gVisor packages (`tun.Go` only). Enabling `with_gvisor` would link both `sagernet/gvisor` and `gvisor.dev/gvisor` (`research/03 §9`).
  - **iOS/tvOS automatic tag**: `build_libbox` adds `-tags-not-macos=with_low_memory`.
- **Linker flags (`sing-box: cmd/internal/build_shared/flags.go:5-15`, `research/03 §2`)**:
  - Standard Apple flags:
    `-X github.com/sagernet/sing-box/constant.Version=<ver> -X runtime.godebugDefault=multipathtcp=0,tlssha1=1 -checklinkname=0 -s -w -buildid=`
  - Add NetBird honest version stamp (per D7 Option A, [ADR 0005](adr/0005-reported-identity.md)):
    `-X github.com/netbirdio/netbird/version.version=0.84.1-<forkname>`
  - **Proto conflict ldflag**: `-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=warn` is **dev-spike only** (when building against unpatched upstream NetBird on macOS). Production / iOS builds use the NetBird fork with Patch 2 (`package netbird.daemon;`) and **must not** ship `conflictPolicy=warn` ([ADR 0002](adr/0002-proto-namespace-conflict.md)).

## 2. `go.mod` changes and dependency conflicts

Verified in the Phase 0 spike (`research/03 §4–§5, §8`):

### 2.1 Conflicts and resolutions

| # | Conflict / Behavior | Cause | Resolution |
|---|---|---|---|
| 1 | `circl/kem/mceliece/mceliece460896` missing | `cunicu.li/go-rosenpass` (from NetBird `client/internal/rosenpass`) requires NetBird's `circl` fork (`research/03 §4.3`) | Add `replace github.com/cloudflare/circl => codeberg.org/cunicu/circl v0.0.0-20230801113412-fec58fc7b5f6` (or eliminate completely if `nb_omit_rosenpass` is enabled in the fork). Verified: zero `cloudflare/circl` packages appear in sing-box's Apple tag set, though non-Apple builds (`sing-vmess`, `sing-shadowtls`) must be audited (`research/SYNTHESIS §6 #6`). |
| 2 | `libdns/route53@v1.5.0` fails to compile against `libdns/libdns@v1.1.1` | NetBird `encryption/route53.go` pulls `libdns/route53 v1.5.0` (libdns v0.2 API) while sing-box pins `libdns v1.1.1` (`research/03 §5`) | **Short-term (unpatched NetBird)**: bump `github.com/libdns/route53` to `v1.6.3`. **Fork (D4)**: `nb_omit_acme` excludes `encryption/route53.go` and `letsencrypt.go`, removing `route53` and all 75 AWS/smithy packages from the client build (`01-netbird-fork.md`). |
| 3 | Runtime `init()` panic on `daemon.LogLevel` | Both repos declare `package daemon;` (`research/03 §5`) | Fixed in NetBird fork Patch 2 ([ADR 0002](adr/0002-proto-namespace-conflict.md)). |
| 4 | `go mod tidy` fails | `tidy` walks `client/embed`'s test graph (`management/server/store`, `testcontainers`, `google.golang.org/api`) and hits `ambiguous import: cloud.google.com/go/compute/metadata` (`research/03 §5`) | Use `go get -tags "$TAGS_APPLE,with_netbird" ...` (or `go mod tidy -e` / explicit `cloud.google.com/go` pin). Acceptable for a personal fork; documented so future agents do not run plain `go mod tidy` blindly. |
| 5 | Shared MVS bumps | Only 3 shared modules move up because of NetBird: `coreos/go-oidc/v3` (`v3.17.0 -> v3.18.0`), `libp2p/go-netroute` (`v0.2.1 -> v0.4.0`), `howett.net/plist` (`v1.0.1 -> v1.0.2-0.20250314...`) (`research/03 §4.1`). | Verified compiling cleanly. NetBird has **no** wireguard-go or pion/ice `replace` directives anymore (`netbirdio/wireguard-go` and `netbirdio/ice/v4` use distinct module paths, `research/03 §4.3`). |

### 2.2 Exact `go.mod` diff from the Phase 0 spike (`research/03 §8`)

In the production fork, add one additional `replace` line pointing `github.com/netbirdio/netbird` to Kyujin's fork tag (`v0.84.1-sb.1`), and remove the `aws-sdk-go-v2` / `libdns/route53` lines once `nb_omit_acme` is active. The verified baseline spike diff against `sing-box v1.15.0-alpha.17` is:

```diff
@@ -79,12 +79,15 @@ require (
 	golang.zx2c4.com/wireguard/wgctrl v0.0.0-20241231184526-a9ab2273dd10
 	google.golang.org/grpc v1.85.0
 	google.golang.org/protobuf v1.36.12
-	howett.net/plist v1.0.1
+	howett.net/plist v1.0.2-0.20250314012144-ee69052608d9
 )

 require (
+	cunicu.li/go-rosenpass v0.5.42 // indirect
...
+	github.com/aws/aws-sdk-go-v2 v1.48.0 // indirect
... (+14 aws-sdk-go-v2 / smithy-go indirect entries; dropped once nb_omit_acme lands)
+	github.com/cloudflare/circl v1.6.3 // indirect
-	github.com/coreos/go-oidc/v3 v3.17.0 // indirect
+	github.com/coreos/go-oidc/v3 v3.18.0 // indirect
...
+	github.com/libdns/route53 v1.6.3 // indirect
-	github.com/libp2p/go-netroute v0.2.1 // indirect
+	github.com/libp2p/go-netroute v0.4.0 // indirect
...
+	github.com/netbirdio/go-nat v0.0.0-20260821095157-6b2c8c5c74e8 // indirect
+	github.com/netbirdio/ice/v4 v4.0.0-20261021152109-d0e5dfacb548 // indirect
+	github.com/netbirdio/netbird v0.84.1 // indirect
+	github.com/netbirdio/wireguard-go v0.0.0-20261021152105-0de46b309cdb // indirect
...
+	gvisor.dev/gvisor v0.0.0-20260219192049-0f2374377e89 // indirect
 )
+
+replace github.com/cloudflare/circl => codeberg.org/cunicu/circl v0.0.0-20230801113412-fec58fc7b5f6
+# Fork override (Phase 0/1):
+# replace github.com/netbirdio/netbird => github.com/<owner>/netbird v0.84.1-sb.1
```

(Full 100-line indirect block is preserved verbatim in `research/03 §8`.)

## 3. Baseline binary size and idle memory numbers (pre-D4 pruning)

Measured in the Phase 0 spike with a realistic reachable `embed` surface (`New/Start/DialContext/ListenTCP/ListenUDP/Status/Stop`) before any `nb_omit_*` pruning (`research/03 §7`):

| Metric | Upstream sing-box (`TAGS_APPLE`) | `+NetBird v0.84.1` (unpruned) | Delta |
|---|---|---|---|
| darwin/arm64 CLI (stripped `-s -w`) | 61,158,722 B (58.3 MiB) | 74,874,626 B (71.4 MiB) | **+13.7 MB (+22.4%)** |
| iOS `Libbox.framework` ios-arm64 static lib | 121,145,416 B (115.5 MiB) | 138,697,560 B (132.3 MiB) | **+17.6 MB (+14.5%)** |
| iOS simulator fat slice (`x86_64 + arm64`) | 241,154,104 B | 275,062,400 B | +33.9 MB |
| `go list -deps` packages (darwin / iOS) | 1,067 / 1,064 | 1,504 / 1,507 | **+437 / +443 pkgs** |
| Idle `phys_footprint` (`sing-box version`, darwin) | 9.6–10.3 MB | **18.9–21.4 MB** | **+~10 MB** (~7.45 MB `gopacket/layers` BSS) |
| Init heap allocations (`GODEBUG=inittrace=1`) | 1.54 MB | 3.61 MB | +2.1 MB |

Every Phase 1–3 footprint pruning commit (D4) must record updated rows against this baseline table.

## 4. Decision D9: Fork naming, licensing, and distribution

Decision: **D9** (Owner: Kyujin; Status: **Accepted** (2026-12-07, #2))

### Context (`research/05 §8`, `research/04 §6`)

1. **sing-box license (`sing-box: LICENSE`)**: **GPLv3-or-later** PLUS an additional §7(c)/(e)-style naming term: *"no derivative work may use the name or imply association with this application without prior consent."*
   - The fork **cannot** be named "sing-box", "SFI", or "SFM", and its bundle ID / display name / icon must not imply official SagerNet association.
2. **NetBird license (`netbird: LICENSE`, `LICENSES/REUSE.toml`)**:
   - **BSD-3-Clause** across `client/`, `shared/`, `dns/`, `route/`, `util/`, `version/`, `flow/`, `encryption/`, etc.
   - **AGPL-3.0-only** only in `management/`, `signal/`, `relay/`, and `combined/`.
   - Verified via `go list -deps ./client/embed`: **zero AGPL directories** enter the client build (`research/05 §8`). Re-verify on `GOOS=ios` after every rebase.
   - BSD-3 requires carrying NetBird's copyright notice and disclaimer, and forbids using "NetBird" / "NetBird GmbH" as product name or endorsement.
3. **Combined binary**: BSD-3 is GPLv3-compatible, so the distributed binary is governed by **GPLv3**. Every recipient (including any TestFlight tester) must be offered the exact Corresponding Source (sing-box fork + NetBird fork commit + app shell commit).
4. **App Store vs TestFlight**: public App Store distribution of a GPLv3 fork faces the well-known GPLv3 §10 ("no further restrictions") conflict without upstream copyright-holder consent (`research/05 §8`).

### Options considered

- **Option D9-A: Rename the fork cleanly, distribute personal-only first (Xcode dev build or private TestFlight to Kyujin's own devices), and ship Corresponding Source + third-party notices for every TestFlight build (recommended).**
  - Pick an original, neutral app/fork name (neither "sing-box"/"SFI" nor "NetBird") and a personal bundle ID (`<personal-reverse-dns>.<forkname>` + `.extension`).
  - Include an "Open Source Licenses / Acknowledgements" screen in the app listing: GPLv3 (sing-box fork + source link/tag), BSD-3-Clause (NetBird), MIT (wireguard-go, pion), Apache-2.0 (gVisor), and Tailscale's BSD-3 notice.
  - For every TestFlight archive uploaded, push matching annotated git tags (or private/public source archive accessible to every TestFlight tester) across all three forks (`sing-box`, `netbird`, `sing-box-for-apple`) so Corresponding Source is always available.
- **Option D9-B: Keep SFI naming locally and sideload via Xcode only.**
  - Still violates sing-box's additional naming term if distributed even to one other tester, and creates confusion on-device alongside upstream SFI.

### Recommendation

**Option D9-A (rename fork + personal-only distribution first + Corresponding Source & notices per TestFlight build)** (`research/SYNTHESIS §4 D9`). Public App Store distribution stays explicitly a non-goal (`00-overview.md §2`).

## 5. Release and TestFlight workflow

1. **Pre-release verification**:
   - Confirm `go list -deps -tags "$TAGS_APPLE,with_netbird,..." ./experimental/libbox` contains **zero** NetBird AGPL packages (`management/`, `signal/`, `relay/`, `combined/`).
   - Confirm `-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=warn` is **not** present in ldflags.
   - Confirm `-X github.com/netbirdio/netbird/version.version=0.84.1-<forkname>` matches the pinned NetBird fork tag (or is intentionally omitted if IT chose D7 Option B).
   - Confirm `Libbox.xcframework` builds cleanly for `ios/arm64` via `gomobile bind` with `with_low_memory` enabled.
2. **Signing**:
   - Paid Apple Developer account; provisioning profiles for both main app and packet-tunnel extension with matching App Group and Keychain Access Group; multicast entitlement removed unless requested and approved (`05-ios-integration.md §1`).
3. **Tagging & source correspondence**:
   - Tag `netbird` fork, `sing-box` fork, and app fork with the same release identifier (e.g., `v0.1.0-nb0.84.1`).
   - Record commit SHAs and build flags in the TestFlight release notes alongside the source repository URL.
