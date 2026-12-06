# 03 — Dependency spike: sing-box v1.15.0-alpha.17 + NetBird `client/embed` in one binary

Date: 2026-12-06/07. Research only: nothing was committed or pushed, and the scratch worktree has been removed.

Labels: **VERIFIED** means I saw it happen in this spike. **INFERRED** means it is reasoning or a reading of the code that I did not run.

## TL;DR

| Question | Answer |
|---|---|
| Does it build for darwin/arm64 CLI with the Apple tag set? | **VERIFIED: yes**, after 1 replace and 1 version bump |
| Does it build for iOS arm64 through the real libbox path (`gomobile bind -target ios`)? | **VERIFIED: yes**, `Libbox.xcframework` was produced |
| Does the binary run? | **VERIFIED: NO, not out of the box.** It panics in `init()` on a protobuf registry conflict (`daemon.LogLevel`, defined by both sing-box `daemon/` and NetBird `client/proto`). **VERIFIED workaround:** link flag `-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=warn`. The proper fix is to rename one proto package. |
| Size delta, darwin CLI (stripped) | 61,158,722 → 74,874,626 B (**+13.7 MB, +22.4%**) |
| Size delta, iOS arm64 static lib in xcframework | 121,145,416 → 138,697,560 B (**+17.6 MB, +14.5%**) |
| Idle memory delta (the NetBird client is never started) | `phys_footprint` ~9.9 MB → ~20.5 MB (**about +10 MB at process start**, darwin CLI, `sing-box version`) |
| Duplicate gVisor? | **No** in the Apple tag set: sing-box Apple builds link no gVisor, and NetBird adds `gvisor.dev/gvisor`, 42 packages. It is the only gVisor. |
| Duplicate wireguard-go? | **Yes**: `sagernet/wireguard-go` (8 packages) and `netbirdio/wireguard-go` (9 packages) are separate module paths, so there is no conflict and no replace, but the code is duplicated |
| Other duplicates | `sagernet/quic-go` and upstream `quic-go/quic-go` v0.64; pion dtls v2+v3, transport v2+v3+v4, turn v3+v4, stun v2+v3 |

## 1. Environment (VERIFIED)

- macOS (Darwin 27.0.0), Apple Silicon. Xcode 27.2, iPhoneOS27.2.sdk.
- Local Go: `go1.26.11 darwin/arm64`, `GOTOOLCHAIN=auto`.
- sing-box `go.mod`: `go 1.26.11`. NetBird v0.84.1 `go.mod`: `go 1.26.0` and `toolchain go1.26.10`. The merged module stays at `go 1.26.11`, so **no toolchain download was needed**.
- gomobile: `github.com/sagernet/gomobile v0.1.12` (pinned in sing-box `go.mod`), installed into a scratch GOBIN.
- NetBird version used: **v0.84.1** (latest stable tag). It worked on the first attempt, so `main` was not tried. INFERRED: `main` (c6e0765ad) needs the same fixes. Its `go.mod` diff against v0.84.1 only bumps x/crypto, x/sys, x/net, grpc 1.85 and protobuf 1.36.12 (all now at or below sing-box's versions), and it drops pion turn/v3 and stun/v2, which would slightly reduce the duplicate pion packages.
- **Environment hazard:** the data volume had 0.2–2 GB free for most of the session. Two early builds failed with `no space left on device`, including the first iOS `gomobile bind`. This came from the machine, not from either project. A second agent sharing this scratchpad also wrote `embed-deps*.txt` and `ios.err`, which I left alone.

## 2. Apple build tag set (VERIFIED, from `cmd/internal/build_libbox/main.go`)

`buildApple()` uses `sharedTags + darwinTags`, adds `with_low_memory` for every target except macOS (`-tags-not-macos=with_low_memory`), and passes `-iosversion=15.0 -trimpath -buildvcs=false` with ldflags from `build_shared.LinkerFlags`:

```
TAGS_APPLE=with_quic,with_wireguard,with_utls,with_naive_outbound,with_clash_api,with_usbip,with_openvpn,with_openconnect,badlinkname,tfogo_checklinkname0,with_tailscale,ts_omit_logtail,ts_omit_ssh,ts_omit_drive,ts_omit_taildrop,ts_omit_webclient,ts_omit_doctor,ts_omit_capture,ts_omit_kube,ts_omit_aws,ts_omit_synology,ts_omit_bird,with_dhcp,grpcnotrace
LDF="-X runtime.godebugDefault=multipathtcp=0,tlssha1=1 -checklinkname=0 -s -w -buildid="
```

`with_gvisor` is **not** in the Apple set. That is why the baseline links no gVisor at all.

## 3. Exact commands

```sh
git -C sing-box checkout worktree add <scratch>/sb-spike v1.15.0-alpha.17 --detach
cd <scratch>/sb-spike

# baseline (original go.mod), darwin CLI
GOOS=darwin GOARCH=arm64 go build -trimpath -buildvcs=false -ldflags "$LDF" -tags "$TAGS_APPLE" -o out/sing-box-base ./cmd/sing-box

# add NetBird
go get github.com/netbirdio/netbird@v0.84.1
# include/netbird.go (see §8) with //go:build with_netbird
go mod edit -replace github.com/cloudflare/circl=codeberg.org/cunicu/circl@v0.0.0-20230801113412-fec58fc7b5f6
GOOS=darwin GOARCH=arm64 go get -tags "$TAGS_APPLE,with_netbird" github.com/netbirdio/netbird/client/embed@v0.84.1
GOOS=darwin GOARCH=arm64 go get -tags "$TAGS_APPLE,with_netbird" github.com/libdns/route53@v1.6.3

# darwin CLI with NetBird
GOOS=darwin GOARCH=arm64 go build -trimpath -buildvcs=false -ldflags "$LDF" -tags "$TAGS_APPLE,with_netbird" -o out/sing-box-nb ./cmd/sing-box
# runnable variant (protobuf conflict workaround)
... -ldflags "$LDF -X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=warn" ... -o out/sing-box-nb-warn

# iOS: plain cgo compile checks first (cheap), then the real libbox path
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC="$(xcrun --sdk iphoneos -f clang) -isysroot $SDK -arch arm64 -miphoneos-version-min=15.0"   # also CGO_CFLAGS/CGO_LDFLAGS
GOOS=ios GOARCH=arm64 CGO_ENABLED=1 go build -trimpath -tags "$TAGS_APPLE,with_low_memory,with_netbird" -o /dev/null github.com/netbirdio/netbird/client/embed
GOOS=ios GOARCH=arm64 CGO_ENABLED=1 go build -trimpath -tags "$TAGS_APPLE,with_low_memory,with_netbird" -o /dev/null ./experimental/libbox
gomobile bind -target ios -libname=box -tags-not-macos=with_low_memory -iosversion=15.0 \
  -trimpath -buildvcs=false -ldflags "$LDF" -tags "$TAGS_APPLE,with_netbird" \
  -o out/ios-nb/Libbox.xcframework ./experimental/libbox
# baseline iOS: same, without with_netbird, run in a copy of the tree with the original go.mod
```

The iOS builds used a separate `GOCACHE` in the scratchpad (about 1.7 GB) so I could delete it afterwards.

## 4. go.mod comparison

### 4.1 Modules shared by both, at different versions (VERIFIED: `go.mod` parse; "selected" = final merged `go.mod`)

sing-box is newer for almost every shared module, so MVS keeps sing-box's version. Only 3 modules move up because NetBird needs them (marked **bold**). NetBird compiled against all of the downgrades it receives (VERIFIED by the build).

| module | sing-box | netbird v0.84.1 | selected |
|---|---|---|---|
| filippo.io/edwards25519 | v1.2.0 | v1.1.1 | v1.2.0 |
| github.com/caddyserver/certmagic | v0.25.3-0.20260421143802-60d9d8b415d6 | v0.21.3 | v0.25.3-… (NetBird `encryption` still compiles) |
| github.com/caddyserver/zerossl | v0.1.5 | v0.1.3 | v0.1.5 |
| github.com/coder/websocket | v1.8.15 | v1.8.14 | v1.8.15 |
| github.com/coreos/go-iptables | v0.8.0 | v0.7.0 | v0.8.0 |
| **github.com/coreos/go-oidc/v3** | v3.17.0 | v3.18.0 | **v3.18.0** |
| github.com/ebitengine/purego | v0.11.3 | v0.9.1 | v0.11.3 |
| github.com/fsnotify/fsnotify | v1.10.1 | v1.9.0 | v1.10.1 |
| github.com/fxamacker/cbor/v2 | v2.9.3 | v2.9.1 | v2.9.3 |
| github.com/huin/goupnp | v1.3.0 | v1.2.0 | v1.3.0 |
| github.com/klauspost/compress | v1.20.2 | v1.18.7 | v1.20.2 |
| github.com/libdns/libdns | v1.1.1 | v0.2.2 | v1.1.1 (**this caused the route53 break, §5**) |
| **github.com/libp2p/go-netroute** | v0.2.1 | v0.4.0 | **v0.4.0** |
| github.com/mdlayher/netlink | v1.11.2 | v1.7.3-0.2025… | v1.11.2 |
| github.com/mdlayher/socket | v0.7.0 | v0.5.1 | v0.7.0 |
| github.com/oschwald/maxminddb-golang | v1.13.1 | v1.12.0 | v1.13.1 |
| github.com/pion/dtls/v3 | v3.1.5 | v3.0.9 | v3.1.5 |
| github.com/pires/go-proxyproto | v0.15.0 | v0.11.0 | v0.15.0 |
| github.com/pkg/sftp | v1.13.10 | v1.13.9 | v1.13.10 |
| github.com/zeebo/blake3 | v0.2.4 | v0.2.3 | v0.2.4 |
| go.uber.org/zap | v1.27.1 | v1.27.0 | v1.27.1 |
| go.yaml.in/yaml/v3 | v3.0.6 | v3.0.5 | v3.0.6 |
| golang.org/x/crypto | v0.59.0 | v0.55.0 | v0.59.0 |
| golang.org/x/exp | 2026-11-24 | 2026-04-10 | 2026-11-24 |
| golang.org/x/mod | v0.43.0 | v0.39.0 | v0.43.0 |
| golang.org/x/net | v0.63.0 | v0.58.0 | v0.63.0 |
| golang.org/x/oauth2 | v0.38.0 | v0.36.0 | v0.38.0 |
| golang.org/x/sync | v0.25.0 | v0.23.0 | v0.25.0 |
| golang.org/x/sys | v0.50.0 | v0.47.0 | v0.50.0 |
| golang.org/x/term | v0.48.0 | v0.45.0 | v0.48.0 |
| golang.org/x/text | v0.44.0 | v0.41.0 | v0.44.0 |
| golang.org/x/time | v0.16.0 | v0.15.0 | v0.16.0 |
| golang.org/x/tools | v0.53.0 | v0.49.0 | v0.53.0 |
| golang.zx2c4.com/wireguard/windows | v1.0.1 | v0.5.3 | v1.0.1 |
| google.golang.org/genproto/googleapis/rpc | 2026-08-17 | 2026-04-01 | 2026-08-17 |
| google.golang.org/grpc | v1.85.0 | v1.80.0 | v1.85.0 |
| google.golang.org/protobuf | v1.36.12 | v1.36.11 | v1.36.12 |
| **howett.net/plist** | v1.0.1 | v1.0.2-0.20250314012144-ee69052608d9 | **v1.0.2-…** |

### 4.2 Same functionality under different module paths (no MVS interaction)

| Area | sing-box | NetBird | Both linked into the Apple build? |
|---|---|---|---|
| gVisor | `github.com/sagernet/gvisor` (in go.mod, **0 packages linked** with Apple tags) | `gvisor.dev/gvisor` 2026-02-19 | Only NetBird's (42 packages). VERIFIED |
| wireguard-go | `github.com/sagernet/wireguard-go` | `github.com/netbirdio/wireguard-go` (a **real module path** since v0.84.x, not a replace) | **Both** (8 + 9 packages). VERIFIED |
| `golang.zx2c4.com/wireguard` | not built | indirect v0.0.0-20231211 (go.mod only) | Only `wireguard/wgctrl` (4 packages, `wgtypes`) is built. VERIFIED |
| quic-go | `github.com/sagernet/quic-go` (21 packages) | `github.com/quic-go/quic-go` v0.64.0 (16 packages, imported by `shared/relay/client/dialer/quic`) | **Both**. VERIFIED |
| tailscale | `github.com/sagernet/tailscale` (207 packages) | none | no conflict |
| pion | dtls/v3, transport/v4, logging | dtls/v2 + v3, transport/v2 + v3, turn/v3 + v4, stun/v2 + v3, mdns/v2, ice (fork `netbirdio/ice/v4`) | Several major versions side by side. VERIFIED |
| miekg/dns | v1.1.72 | v1.1.72 | identical |

### 4.3 NetBird `replace` directives (v0.84.1 has only 3)

| replace | Needed for `client/embed`? | Evidence |
|---|---|---|
| `github.com/cloudflare/circl => codeberg.org/cunicu/circl v0.0.0-20230801113412-fec58fc7b5f6` | **YES** | VERIFIED: without it, `cunicu.li/go-rosenpass` fails with `cannot find module providing package github.com/cloudflare/circl/kem/mceliece/mceliece460896` (path: `client/embed → client/internal → client/internal/rosenpass → cunicu.li/go-rosenpass`) |
| `github.com/mailru/easyjson => netbirdio/easyjson` | no | not in the embed import graph. VERIFIED (build passes without it) |
| `github.com/wailsapp/wails/v3 => netbirdio/wails` | no | UI only. VERIFIED (same) |

The `golang.zx2c4.com/wireguard => netbirdio/wireguard-go` replace that older NetBird versions used **no longer exists**. NetBird now imports `github.com/netbirdio/wireguard-go` directly, so nothing in sing-box's graph is redirected. VERIFIED.

**Is the circl replace safe for sing-box?** VERIFIED: with the Apple tags, **no** `github.com/cloudflare/circl/...` package is in sing-box's baseline `go list -deps`. Only `sing-vmess` and `sing-shadowtls` require it in `go.mod`, at v1.3.7. INFERRED: other tag sets, such as Linux/Android/Windows builds that compile those protocols, could pick up the 2023 cunicu fork in place of circl v1.6.3. Check `go list -deps` per platform before upstreaming. The cleaner fix is an upstream go-rosenpass that builds against circl mainline, or making rosenpass optional.

## 5. Conflicts and resolutions

| # | Symptom | Forced by | Resolution | Status |
|---|---|---|---|---|
| 1 | `cannot find module providing package github.com/cloudflare/circl/kem/mceliece/mceliece460896` | `cunicu.li/go-rosenpass` (from NetBird `client/internal/rosenpass`) | add NetBird's circl → cunicu replace | VERIFIED resolved |
| 2 | `github.com/libdns/route53@v1.5.0/client.go: invalid composite literal type libdns.Record`, `record.Value undefined` … | NetBird `encryption/route53.go` imports `libdns/route53` v1.5.0 (libdns v0.2 API). sing-box pins `libdns/libdns` v1.1.1 (v1 API, used by certmagic/acmez). `encryption` is pulled in by `shared/management/client` and `shared/signal/client`. | bump `github.com/libdns/route53` to **v1.6.3** (libdns v1 API). NetBird only uses `&route53.Provider{}`, so it compiles unchanged. This also bumps aws-sdk-go-v2 (route53 v1.42 → v1.70, sts, sso, …) | VERIFIED resolved |
| 3 | **Runtime panic at init:** `proto: file "daemon/started_service.proto" has a name conflict over daemon.LogLevel; previously from "github.com/netbirdio/netbird/client/proto"; currently from "github.com/sagernet/sing-box/daemon"` | both projects declare `package daemon;` in `.proto`. The conflicting names are `daemon.LogLevel` and its values `TRACE/DEBUG/INFO/WARN/ERROR/FATAL/PANIC` (9 warnings, nothing else). libbox imports `sing-box/daemon` (VERIFIED in `go list -deps`), so iOS is affected too (INFERRED; I could not run the iOS binary) | Workaround (VERIFIED, darwin): `-ldflags "-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=warn"`, or env `GOLANG_PROTOBUF_REGISTRATION_CONFLICT=warn`. The process then starts and prints 9 warnings. Proper fix (INFERRED): change the proto package on one side (e.g. a sing-box-side `option go_package` + `package sing_box.daemon`, which renames gRPC service paths `/daemon.StartedService/*` and breaks clients that rely on them), or patch NetBird's `client/proto` package name in a fork. With `warn`, global name lookup of `daemon.LogLevel` (protojson, Any, grpc reflection) resolves to NetBird's enum. Wire encoding is unaffected. | **Workaround only, not resolved properly** |
| 4 | `go mod tidy` fails | tidy walks the **tests** of `client/embed` (`embed.test → management/server/store → testcontainers`, `idp/dex`, `google.golang.org/api`, …), downloads about 2 GB, and also reported `ambiguous import: cloud.google.com/go/compute/metadata` found in `cloud.google.com/go v0.26.0` and `cloud.google.com/go/compute/metadata v0.9.0` | Not resolved. The spike used `go get -tags … <pkg>` in place of tidy, so `go.mod` is **not tidy**: `github.com/netbirdio/netbird` is marked `// indirect`. INFERRED fix: require `cloud.google.com/go` at a split-module version, or run `go mod tidy -e`. Expect a much larger `go.sum` (test-only modules) | **UNRESOLVED (tidy hygiene only; builds work)** |
| 5 | `no space left on device` during `go mod tidy` and the first `gomobile bind` | the host disk, not the code | `go mod tidy` had pulled all `sagernet/cronet-go/lib/*` platform modules (~1 GB) into `~/go/pkg/mod`; I deleted the ones other than darwin_arm64/ios_arm64. iOS builds used a scratch GOCACHE. Retried once space was available. | environment |

## 6. Build results

| Target | Without NetBird | With `with_netbird` |
|---|---|---|
| darwin/arm64 `./cmd/sing-box` (go build) | VERIFIED OK | VERIFIED OK (after fixes 1 and 2) |
| darwin/arm64, run `sing-box version` | VERIFIED OK | VERIFIED **panic** (#3). OK with `conflictPolicy=warn` |
| ios/arm64 cgo `go build client/embed` | n/a | VERIFIED OK |
| ios/arm64 cgo `go build ./experimental/libbox` | — | VERIFIED OK |
| `gomobile bind -target ios ./experimental/libbox` (real libbox path, outputs ios-arm64 + ios-arm64_x86_64-simulator slices) | VERIFIED OK (1m26s, warm cache) | VERIFIED OK (2m14s) |
| run on an iOS device or simulator | not attempted | not attempted. INFERRED: same panic as darwin unless the ldflag is added |

No cgo or iOS-specific compile errors came from NetBird. Its iOS-specific files (`*_ios.go`) compiled under `GOOS=ios`. VERIFIED.

## 7. Sizes, dependency count, memory

### Binary size (VERIFIED)

| Artifact | Base | +NetBird | Δ |
|---|---|---|---|
| darwin CLI, stripped (`-s -w`) | 61,158,722 | 74,874,626 | **+13,715,904 (+22.4%)** |
| darwin CLI, stripped, blank import only (linker dropped most of it) | — | 66,502,562 | +5.3 MB (init-reachable code only) |
| darwin CLI, unstripped | 93,001,650 | 113,473,058 | +20.5 MB |
| iOS `Libbox.framework` ios-arm64 (static archive) | 121,145,416 | 138,697,560 | **+17,552,144 (+14.5%)** |
| iOS simulator fat slice (x86_64 + arm64) | 241,154,104 | 275,062,400 | +33.9 MB |

The size numbers come from a shim that keeps the real embed surface reachable (`New/Start/DialContext/ListenTCP/ListenUDP/Status/Stop`), so they reflect real usage. A bare blank import understates the cost.

### `go list -deps` count (VERIFIED)

| | Base | +NetBird | Δ |
|---|---|---|---|
| darwin `./cmd/sing-box` | 1,067 | 1,504 | +437 |
| ios `./experimental/libbox` (with `with_low_memory`) | 1,064 | 1,507 | +443 |

New packages by module (darwin): netbird 162, aws-sdk-go-v2 52 (+ smithy-go 23, both only for `encryption` → route53), gvisor 42, pion dtls 18, quic-go 16, circl (cunicu) 13, pion turn 12, pion transport 11, netbirdio/wireguard-go 9, gopsutil 6, netbirdio/ice 5, and others.

### Largest new contributions (from `go tool nm -size` diff of the unstripped darwin binaries; approximate, because pclntab/type metadata are not attributed to a package)

| Δ bytes | Package | Notes |
|---|---|---|
| 8,067,564 | github.com/google/gopacket/layers | **~7.45 MB of this is BSS**: `EthernetTypeMetadata`/`PPPTypeMetadata [65536]EnumMetadata` + error decoders, **all written in `init()`** (65,536-entry loops in `enums_generated.go`). It is imported by NetBird `uspfilter`, `uspfilter/conntrack`, `client/internal/dns` and `util/capture` |
| 241,680 | github.com/quic-go/quic-go | second QUIC stack (relay QUIC dialer) |
| 190,264 | gvisor.dev/gvisor/pkg/tcpip/stack | |
| 162,881 | gvisor.dev/gvisor/pkg/tcpip/transport/tcp | |
| 158,176 | github.com/netbirdio/netbird/client/vnc/server | **VNC server** linked in via `client/internal` (+ `ebitengine/purego`) |
| 151,532 | gopkg.in/yaml.v3 | `client/status` |
| 142,032 | github.com/netbirdio/ice/v4 | |
| 133,708 | netbird/shared/management/proto | |
| 132,284 | netbird/client/internal | |
| 110,964 | gvisor.dev/gvisor/pkg/tcpip/network/ipv6 | |
| 108,538 | netbird/client/internal/dns | |
| 107,608 | netbird/client/internal/peer | |
| 104,652 | netbirdio/wireguard-go/device | duplicate of sagernet/wireguard-go/device |
| 103,916 | github.com/google/gopacket | |
| 98,512 | netbird/client/proto | the conflicting `daemon` proto |
| 90,776 | netbird/client/ssh/server | SSH server (gliderlabs/ssh) is linked in too |

By module, the other big ones are: gvisor about 844 KB, netbird about 2.1 MB, aws-sdk-go-v2 about 190 KB, prometheus client_golang 57 KB, `go-tpm`. Whole-binary segment deltas: T +5.3 MB, R +10.5 MB, D +0.1 MB, **B +7.6 MB**.

### Idle memory (VERIFIED on darwin; INFERRED to carry over to iOS)

`/usr/bin/time -l ./sing-box version` (3 runs each). This is process start plus `init()` only. NetBird is never started.

| | max RSS | peak `phys_footprint` |
|---|---|---|
| base | 34.4–35.2 MB | 9.6–10.3 MB |
| +NetBird (`conflictPolicy=warn`) | 48.6–51.1 MB | **18.9–21.4 MB** |

`GODEBUG=inittrace=1`: init heap allocations go from 1.54 MB to 3.61 MB (+2.1 MB). The largest is `gopacket/layers` at 466 KB heap, on top of its 7.45 MB of BSS. Next are `client/proto`, `management/proto`, `management/domain`, and the aws-sdk endpoint/schema tables.

**The iOS Network Extension implication matters most here (INFERRED):** `phys_footprint` is what jetsam counts against the NE memory limit. With this build, about 10 MB of the NE budget is gone before a NetBird peer exists. On top of that, a running engine adds gVisor netstack buffers, a second wireguard-go device and pools, ICE/pion and the relay connections. gopacket's dirtied, pointer-holding BSS is also scanned by the GC on every cycle.

## 8. Final diff needed to make it build

`include/netbird.go` (spike version; production code would register an endpoint or outbound instead of the `init()` shim):

```go
//go:build with_netbird

package include

import (
	"context"
	"os"

	"github.com/netbirdio/netbird/client/embed"
)

// Spike only: keep the realistic embed surface reachable so the linker
// does not dead-code-eliminate it. Never triggered at runtime.
func init() {
	if os.Getenv("SB_NETBIRD_SPIKE") != "1" {
		return
	}
	ctx := context.Background()
	client, err := embed.New(embed.Options{DeviceName: "spike", SetupKey: os.Getenv("NB_SETUP_KEY"), ManagementURL: os.Getenv("NB_MGMT")})
	if err != nil {
		return
	}
	if client.Start(ctx) != nil {
		return
	}
	if conn, err := client.DialContext(ctx, "tcp", "100.64.0.1:80"); err == nil {
		conn.Close()
	}
	if l, err := client.ListenTCP(":80"); err == nil {
		l.Close()
	}
	if pc, err := client.ListenUDP(":53"); err == nil {
		pc.Close()
	}
	_, _ = client.Status()
	_ = client.Stop(ctx)
}
```

Required link flag (until the proto conflict is fixed properly):

```
-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=warn
```

`go.mod` diff against v1.15.0-alpha.17 (VERIFIED builds; **not tidy**, see conflict #4):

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
 	filippo.io/edwards25519 v1.2.0 // indirect
 	filippo.io/hpke v0.4.0 // indirect
+	github.com/DeRuina/timberjack v1.4.2 // indirect
+	github.com/Microsoft/go-winio v0.6.2 // indirect
@@
+	github.com/aws/aws-sdk-go-v2 v1.48.0 // indirect
+	github.com/aws/aws-sdk-go-v2/config v1.33.18 // indirect
+	github.com/aws/aws-sdk-go-v2/credentials v1.21.0 // indirect
+	github.com/aws/aws-sdk-go-v2/feature/ec2/imds v1.20.9 // indirect
+	github.com/aws/aws-sdk-go-v2/internal/configsources v1.5.12 // indirect
+	github.com/aws/aws-sdk-go-v2/internal/endpoints/v2 v2.8.12 // indirect
+	github.com/aws/aws-sdk-go-v2/internal/ini v1.8.3 // indirect
+	github.com/aws/aws-sdk-go-v2/internal/v4a v1.5.12 // indirect
+	github.com/aws/aws-sdk-go-v2/service/internal/accept-encoding v1.13.25 // indirect
+	github.com/aws/aws-sdk-go-v2/service/internal/presigned-url v1.14.12 // indirect
+	github.com/aws/aws-sdk-go-v2/service/route53 v1.70.10 // indirect
+	github.com/aws/aws-sdk-go-v2/service/signin v1.13.1 // indirect
+	github.com/aws/aws-sdk-go-v2/service/sso v1.39.5 // indirect
+	github.com/aws/aws-sdk-go-v2/service/ssooidc v1.44.5 // indirect
+	github.com/aws/aws-sdk-go-v2/service/sts v1.52.0 // indirect
+	github.com/aws/smithy-go v1.28.9 // indirect
+	github.com/beorn7/perks v1.0.1 // indirect
+	github.com/cespare/xxhash/v2 v2.3.0 // indirect
+	github.com/cilium/ebpf v0.22.0 // indirect
+	github.com/cloudflare/circl v1.6.3 // indirect
-	github.com/coreos/go-oidc/v3 v3.17.0 // indirect
+	github.com/coreos/go-oidc/v3 v3.18.0 // indirect
+	github.com/flynn/noise v1.1.0 // indirect
+	github.com/gliderlabs/ssh v0.3.9-0.20250127223818-909fa952d4e4 // indirect
+	github.com/golang-jwt/jwt/v5 v5.3.1 // indirect
+	github.com/golang/protobuf v1.5.4 // indirect
+	github.com/google/go-tpm v0.9.8 // indirect
+	github.com/gopacket/gopacket v1.4.0 // indirect
+	github.com/grpc-ecosystem/grpc-gateway/v2 v2.26.3 // indirect
+	github.com/hashicorp/errwrap v1.1.0 // indirect
+	github.com/hashicorp/go-multierror v1.1.1 // indirect
+	github.com/hashicorp/go-version v1.7.0 // indirect
+	github.com/jezek/xgb v1.3.0 // indirect
+	github.com/jmespath/go-jmespath v0.4.1-0.20220621161143-b0104c826a24 // indirect
+	github.com/kirides/go-d3d v1.0.1 // indirect
+	github.com/libdns/route53 v1.6.3 // indirect
-	github.com/libp2p/go-netroute v0.2.1 // indirect
+	github.com/libp2p/go-netroute v0.4.0 // indirect
+	github.com/lrh3321/ipset-go v0.0.0-20250619021614-54a0a98ace81 // indirect
+	github.com/lufia/plan9stats v0.0.0-20240513124658-fba389f38bae // indirect
+	github.com/mdlayher/genetlink v1.4.0 // indirect
+	github.com/mitchellh/hashstructure/v2 v2.0.2 // indirect
+	github.com/munnerz/goautoneg v0.0.0-20191010083416-a7dc8b61c822 // indirect
+	github.com/netbirdio/go-nat v0.0.0-20260821095157-6b2c8c5c74e8 // indirect
+	github.com/netbirdio/ice/v4 v4.0.0-20261021152109-d0e5dfacb548 // indirect
+	github.com/netbirdio/netbird v0.84.1 // indirect
+	github.com/netbirdio/wireguard-go v0.0.0-20261021152105-0de46b309cdb // indirect
+	github.com/petermattis/goid v0.0.0-20250303134427-723919f7f203 // indirect
+	github.com/pion/dtls/v2 v2.2.10 // indirect
+	github.com/pion/mdns/v2 v2.0.7 // indirect
+	github.com/pion/randutil v0.1.0 // indirect
+	github.com/pion/stun/v2 v2.0.0 // indirect
+	github.com/pion/stun/v3 v3.1.0 // indirect
+	github.com/pion/transport/v2 v2.2.4 // indirect
+	github.com/pion/transport/v3 v3.1.1 // indirect
+	github.com/pion/turn/v3 v3.0.1 // indirect
+	github.com/pion/turn/v4 v4.1.1 // indirect
+	github.com/pkg/errors v0.9.1 // indirect
+	github.com/power-devops/perfstat v0.0.0-20240221224432-82ca36839d55 // indirect
+	github.com/prometheus/client_golang v1.24.1 // indirect
+	github.com/prometheus/client_model v0.6.3 // indirect
+	github.com/prometheus/common v0.71.0 // indirect
+	github.com/prometheus/procfs v0.21.1 // indirect
+	github.com/quic-go/quic-go v0.64.0 // indirect
+	github.com/shirou/gopsutil/v4 v4.25.8 // indirect
+	github.com/sirupsen/logrus v1.9.4 // indirect
+	github.com/skratchdot/open-golang v0.0.0-20200116055534-eef842397966 // indirect
+	github.com/things-go/go-socks5 v0.0.4 // indirect
+	github.com/ti-mo/conntrack v0.5.1 // indirect
+	github.com/ti-mo/netfilter v0.5.2 // indirect
+	github.com/tklauser/go-sysconf v0.3.15 // indirect
+	github.com/tklauser/numcpus v0.10.0 // indirect
+	github.com/vishvananda/netlink v1.3.1 // indirect
+	github.com/wlynxg/anet v0.0.5 // indirect
+	github.com/yusufpapurcu/wmi v1.2.4 // indirect
+	github.com/zcalusic/sysinfo v1.1.3 // indirect
+	golang.zx2c4.com/wireguard v0.0.0-20231211153847-12269c276173 // indirect
+	google.golang.org/genproto/googleapis/api v0.0.0-20260817212433-ac3dfec99bb1 // indirect
+	gopkg.in/yaml.v3 v3.0.1 // indirect
+	gvisor.dev/gvisor v0.0.0-20260219192049-0f2374377e89 // indirect
 )
+
+replace github.com/cloudflare/circl => codeberg.org/cunicu/circl v0.0.0-20230801113412-fec58fc7b5f6
```

`go.sum`, trimmed: +224 lines and 0 removed, covering 131 distinct `module@version` entries. These are the modules listed above plus `codeberg.org/cunicu/circl@v0.0.0-20230801113412-fec58fc7b5f6`, older `go.mod`-only entries pulled in by MVS (aws-sdk intermediate versions, libdns/route53 v1.5.0, go-oidc v3.18.0, go-netroute v0.4.0, howett.net/plist pseudo-version), and `/go.mod` hashes for NetBird's whole requirement graph.

## 9. Unresolved and open items

1. **Proto namespace conflict (`daemon.LogLevel`)** has only a link-flag workaround. It needs a real decision: rename sing-box's proto package, which changes gRPC paths, or carry a NetBird fork. This is the only true blocker for shipping, and it is cheap to fix.
2. **Idle footprint +~10 MB.** About 7.5 MB comes from `google/gopacket/layers` BSS that `init()` dirties. Options (INFERRED): (a) upstream NetBird or fork: replace the gopacket layer decoding in `uspfilter`/`conntrack`/`dns`/`capture` with hand-rolled parsing, or move to `github.com/gopacket/gopacket` with lazy tables (needs checking; it is also in the graph at v1.4.0); (b) build-tag out `util/capture`, the VNC server, the SSH server, metrics/prometheus, and `encryption`→route53/aws-sdk, which are all reachable from `client/internal` today. Each needs a NetBird-side build tag or a fork.
3. **Duplicate stacks:** two wireguard-go copies and two QUIC stacks. pion has several major versions side by side. gVisor is **not** duplicated in the Apple tag set, but it would be if sing-box were ever built with `with_gvisor`: `sagernet/gvisor` and `gvisor.dev/gvisor` are different module paths with the same package names. That compiles but doubles the code.
4. `go mod tidy` is not clean (test-only graph, and the `cloud.google.com/go/compute/metadata` ambiguous import). It does not block builds, but it would block an upstream PR.
5. The circl replace is global: check other platforms' tag sets so it does not silently swap circl for sing-box protocols (vmess/shadowtls).
6. Not tested: actually starting a NetBird peer on iOS, tvOS slices, and the macOS libbox slice (same code, expected to behave like the darwin CLI).

## 10. Housekeeping

- The scratch worktree was removed with `git worktree remove --force`. The source repos were not modified.
- `~/go/pkg/mod` grew from about 1.5 GB to about 2.0 GB (NetBird graph and sing-box deps the cache did not have yet). I removed the cronet-go platform libraries that `go mod tidy` had downloaded and that the Apple builds do not need.
