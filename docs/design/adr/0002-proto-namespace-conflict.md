# ADR 0002: Protobuf `daemon` namespace conflict resolution

Summary: This ADR covers **Decision D2**: how to resolve the runtime `init()` panic caused by both sing-box (`daemon/started_service.proto`) and NetBird (`client/proto/daemon.proto`) declaring protobuf `package daemon;` and defining `daemon.LogLevel`. The recommendation is to rename NetBird's proto package in the NetBird fork and reserve the linker flag workaround for local development spikes only.

Status: Draft (2026-12-07)
Decision: **D2** (Owner: Kyujin; Status: **Accepted** (2026-12-07, #2))

## Context

During the Phase 0 dependency spike (`research/03 §5 conflict #3`), compiling sing-box with `github.com/netbirdio/netbird/client/embed` succeeded, but executing the binary panicked immediately inside `init()`:

```text
proto: file "daemon/started_service.proto" has a name conflict over daemon.LogLevel;
previously from "github.com/netbirdio/netbird/client/proto";
currently from "github.com/sagernet/sing-box/daemon"
```

Verified in source:
- `sing-box: daemon/started_service.proto:3,79` declares `package daemon;` and `enum LogLevel`.
- `netbird: client/proto/daemon.proto:9` declares `package daemon;` and defines `enum LogLevel` with the same enum value names (`TRACE`/`DEBUG`/`INFO`/`WARN`/`ERROR`/`FATAL`/`PANIC`, producing 9 registration conflicts total, `research/03 §5`).
- `experimental/libbox` imports `sing-box/daemon` (`research/03 §5`), so iOS builds hit the exact same panic at process start.

Because `google.golang.org/protobuf` enforces unique full proto names in `protoregistry.GlobalTypes` and `GlobalFiles` by default, any binary linking both packages crashes before `main()` runs.

## Options considered

### Option A: Rename NetBird's `client/proto` package in the NetBird fork

- Change `package daemon;` in `netbird: client/proto/daemon.proto:9` (for example, to `package netbird.daemon;`) and regenerate `client/proto/daemon.pb.go` via `./client/proto/generate.sh`.
- Pros:
  - Zero runtime warnings and no global `protoregistry` mutation.
  - Preserves sing-box's gRPC service paths (`/daemon.StartedService/*`) verbatim, so `sing-box-for-apple`'s Swift gRPC client and any tooling talking to `command.sock` require no wire changes (`research/03 §5`, `research/SYNTHESIS §4 D2`).
  - Safe for NetBird embed: `client/embed` runs in-process and never speaks the NetBird daemon IPC gRPC protocol to an external NetBird daemon or UI. (Only NetBird's local CLI-to-daemon IPC uses `client/proto`; management and signal use `shared/management/proto` and `shared/signal/proto`, which are untouched.)
  - A NetBird fork is already mandatory for iOS (`adr/0004-netbird-fork-strategy.md`), so this adds one small, clean patch.
- Cons:
  - Must be re-applied (or re-generated) when rebasing the NetBird fork across `daemon.proto` edits.
  - The forked NetBird binary's own `netbird` CLI cannot talk to an unpatched NetBird daemon (irrelevant for this project, which only imports `client/embed`).

### Option B: Rename sing-box's `daemon` proto package

- Change `package daemon;` in `sing-box: daemon/started_service.proto:3` to `package sing_box.daemon;` and regenerate.
- Pros:
  - Keeps NetBird's proto untouched.
- Cons:
  - Changes every gRPC method path from `/daemon.StartedService/*` to `/sing_box.daemon.StartedService/*` (`research/03 §5`).
  - Breaks compatibility with unmodified `sing-box-for-apple` Swift clients or any external CLI expecting `/daemon.StartedService/*`, creating permanent merge friction against upstream sing-box and sing-box-for-apple.

### Option C: Linker flag workaround (`protoregistry.conflictPolicy=warn`)

- Pass `-ldflags "-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=warn"` in every build (`research/03 §3, §5`).
- Pros:
  - Zero code changes to either repo; already verified on darwin CLI (`research/03 §6`).
- Cons:
  - Emits 9 warnings to stderr on every process start.
  - Silently shadows `daemon.LogLevel` in `protoregistry.GlobalTypes` (global lookups for protojson, `Any`, or gRPC reflection resolve to whichever package initialized first, i.e., NetBird's enum, `research/03 §5`).
  - Fragile if any future sing-box or NetBird proto adds another colliding message name in `package daemon;`, which would silently corrupt reflection or `Any` unmarshaling.

### Option D: Stop importing `client/proto` from `client/embed`

- Trace why `client/embed` transitively imports `client/proto` (for example, `client/embed/capture.go` or `client/internal` helpers) and break that import edge with a build tag.
- Pros:
  - Also drops ~98.5 KB of unused `client/proto` code and init heap allocations (`research/03 §7`).
- Cons:
  - Requires auditing all transitive importers of `client/proto` in `client/internal`; may touch more files than renaming the package. Can be combined with Option A as part of D4 footprint pruning if the import edge is narrow.

## Recommendation

**Option A (rename NetBird's `client/proto` package in the fork)**, with Option C kept strictly as a dev-only convenience when testing against an unpatched upstream NetBird commit on macOS (`research/SYNTHESIS §4 D2`). If footprint work under D4 later removes `client/proto` from the embed import graph entirely (Option D), Option A remains a safe backstop.

## Consequences

- `01-netbird-fork.md` includes the `client/proto/daemon.proto` package rename (`package netbird.daemon;`) and regeneration step as Patch #2 in the mandatory fork patch set.
- `07-build-and-release.md` documents the `conflictPolicy=warn` ldflag only for unpatched macOS spike builds and explicitly prohibits shipping it in iOS / TestFlight builds.
- `sing-box: daemon/started_service.proto` and all `/daemon.StartedService/*` paths remain untouched, minimizing diff against upstream sing-box and `sing-box-for-apple`.
