# ADR 0005: Reported peer identity, version, and posture honesty

Summary: This ADR covers **Decision D7**: what OS name, OS version, NetBird version, UI version, and device hostname the embedded NetBird client reports to company management. Unpatched `client/embed` on iOS reports broken placeholder strings (`sysName`, `swVersion`, `development`) that fail posture checks. The recommendation is honest, self-identifying reporting agreed with company IT, never spoofing official NetBird UI identifiers.

Status: Draft (2026-12-07)
Decision: **D7** (Owner: IT sign-off, proposed by Kyujin; Status: **Accepted by owner** (2026-12-07); IT confirms compatibility in #8)

## Context

On every `Login` and `SyncMeta`, NetBird sends `PeerSystemMeta` (`netbird: shared/management/proto/management.proto:261-284`, `research/02 §8`, `research/05 §1.3, §6`). Management displays these fields in the admin dashboard and evaluates posture checks against them (`netbird: shared/management/networkmap/nmdata/posture*.go`).

With unpatched `client/embed` under `GOOS=ios` (`research/02 §8`, `research/05 §6`):
- `OS` and `Kernel` default to the literal `"sysName"` (`netbird: client/system/info_ios.go:20-45`).
- `OSVersion` and `KernelVersion` default to the literal `"swVersion"`, which fails `OSVersionCheck` (`nmdata/posture_os_version.go:28-46`).
- `NetbirdVersion` defaults to `"development"` (`netbird: version/version.go:11-25`). It fails `NBVersionCheck` because semver parsing errors (`nmdata/posture_nb_version.go:19-23`), while paradoxically being treated as "newest" for protocol feature gating (`research/05 §6`).
- `Hostname` defaults to `"hostname"` unless `embed.Options.DeviceName` is set (`client/system/info_ios.go:40`).
- `UIVersion` is empty because outgoing gRPC `user-agent` does not start with `"netbird"` (`client/system/info.go:158-171`).
- `Flags.blockInbound` is `true` when `BlockInbound=true` is configured, making the client-only posture visible in the dashboard (`research/05 §5`).

Hard policy constraint from the project brief (`research/00 §8`): **do not spoof official NetBird client identifiers or versions to bypass posture checks.**

## Options considered

### Option A: Honest OS metadata + vendored NetBird version with fork suffix (`<nbver>-<forkname>`)

- Pass the real iOS `UIDevice.systemName` and `UIDevice.systemVersion` from Swift into Go via the NetBird fork's `OsNameCtxKey` / `OsVersionCtxKey` hook (`research/02 §6, §8`).
- Stamp `github.com/netbirdio/netbird/version.version` at build time via `-ldflags` to `<vendored-netbird-version>-<forkname>` (for example, `0.84.1-myvpn`).
  - NetBird's `sanitizeVersion` keeps only the segment before `-` (`netbird: version/compare.go:9-13`, `research/05 §6`), so `NBVersionCheck` and protocol feature gates (such as DNS forwarder port 22054 and lazy connection support >= 0.45.0, `research/05 §5`) evaluate the real underlying NetBird engine version (`0.84.1`), while the dashboard clearly shows the `-<forkname>` suffix.
- Leave `UIVersion` empty (never set a `netbird-ios/...` user-agent).
- Set `DeviceName` to a self-identifying hostname such as `<user>-iphone-<forkname>`.
- Report `BlockInbound=true` and `DisableServerRoutes=true` truthfully in `Flags`.

### Option B: Honest OS metadata + leave `NetbirdVersion="development"` + IT policy exemption

- Report real iOS `OS` / `OSVersion` and a self-identifying `DeviceName`, but leave `NetbirdVersion` at its default `"development"`.
- Ask IT to exempt this specific peer (or a dedicated group) from `NBVersionCheck`, if the company uses `NBVersionCheck`.
- Pros:
  - Zero ambiguity that this is a custom build, even at a glance without reading a version suffix.
- Cons:
  - Fails `NBVersionCheck` unless IT adds a policy exception.
  - Management treats `"development"` as "newest" for feature gating (`research/05 §6`), which is slightly less accurate than reporting the true `0.84.1` engine version if the fork lags behind a newer management server.

### Option C: Stamp plain upstream version (`0.84.1`) with no suffix

- Rejected as a default because admins scanning the peer list cannot distinguish the custom embed build from an official NetBird client unless they also inspect `Hostname` or `UIVersion`.

## Recommendation

**Option A (`<nbver>-<forkname>`, real iOS OS name/version, empty `UIVersion`, self-identifying `DeviceName`)**, subject to explicit IT approval (`research/SYNTHESIS §4 D7`). If IT prefers Option B (exempted peer with `"development"`), switch the `-X` build flag to omit the version stamp; no code change is needed.

## Verification of reported fields

| `PeerSystemMeta` field | Proposed value (iOS) | Mechanism |
|---|---|---|
| `goOS` | `"ios"` | Go runtime (`info_ios.go`) |
| `OS`, `kernel` | Real `UIDevice.current.systemName` (e.g., `"iOS"`) | Fork hook (`OsNameCtxKey`) from Swift `PlatformInterface` |
| `OSVersion`, `kernelVersion` | Real `UIDevice.current.systemVersion` (e.g., `"26.2"`) | Fork hook (`OsVersionCtxKey`) from Swift `PlatformInterface` |
| `netbirdVersion` | `"0.84.1-<forkname>"` (or `"development"` if IT prefers Option B) | Build-time `-ldflags -X` |
| `uiVersion` | `""` (empty) | Untouched (never claims `netbird-*`) |
| `hostname` | `"<user>-iphone-<forkname>"` (configurable via `device_name`) | `embed.Options.DeviceName` |
| `flags.blockInbound` | `true` | `embed.Options.BlockInbound` |
| `flags.disableServerRoutes` | `true` | Forced by `client/embed` (`embed.go:219`) |

## Consequences

- `01-netbird-fork.md` includes Patch #3 exposing `OSName` and `OSVersion` options in `embed.Options` (populating `system.OsNameCtxKey` and `system.OsVersionCtxKey`).
- `05-ios-integration.md` passes `UIDevice.current.systemName` and `systemVersion` from Swift through `libbox`.
- `06-auth-identity-and-policy.md` includes the version-string question in the IT sign-off questionnaire so Option A vs Option B is agreed before joining the company network.
- `ProcessCheck` and `CertificateCheck` on iOS return empty and fail, matching the official NetBird iOS app (`research/05 §6`).
