# Turso.jl — Sync Feature Design Spec

**Date:** 2026-06-21
**Status:** Approved (pending written-spec review)

## 1. Purpose

Bind Turso's **sync** feature — bidirectional replication between a local
SQLite-compatible database and a Turso Cloud remote — to Julia. Sync ships as a
**separate native library** (`turso_sync_sdk_kit`) layered over the existing
`turso_sdk_kit` that the base package already wraps. This binding adds raw FFI
over that second library plus an idiomatic high-level driver, exposed as a
separate `@use`-able module so the base package gains no sync/HTTP dependency.

### Scope

In scope:
- Build and dlopen the second native library (`libturso_sync`).
- Raw 1:1 FFI over `sync/sdk-kit/turso_sync.h` (7 structs, 2 enums, 28 functions).
- High-level `SyncDB` with `connect` / `pull` / `push` / `stats` / `checkpoint` / `close`.
- The caller-driven async **IO pump**: HTTP (via `jkroso/HTTP.jl`) + atomic file read/write.
- Integration of the async **synced connection** into the existing `DB`/`Stmt`
  step loop so `execute`, iteration, Tables.jl, etc. work unchanged on a synced DB.
- A gated integration test against a local `tursodb --sync-server`.

Out of scope (deferred):
- Special API for partial sync and remote encryption — the relevant config
  fields are exposed as pass-through kwargs only (YAGNI).
- Concurrent / non-blocking sync (operations are blocking on the calling task,
  matching the existing "serialize access yourself" contract).
- Prebuilt sync binaries via a JLL.

## 2. Foundation: the sync C API

`turso_sync_sdk_kit` (`crate-type = ["lib","cdylib","staticlib"]`) is a distinct
cdylib whose authoritative header is `sync/sdk-kit/turso_sync.h` (it `#include`s
`turso.h`). It is **caller-driven and async**: the Rust side performs no network
or file IO itself — it queues IO requests that the caller executes and feeds back.
Turso's own Go binding (`bindings/go/bindings_sync.go` + `driver_sync.go`) is the
reference implementation this design follows.

### Surface (from `turso_sync.h`)

**Shared types** (from `turso.h`, already in `capi.jl`): `turso_database_config_t`
(reused — `async_io` **must** be `1` for sync), `turso_slice_ref_t` (`{const void* ptr; size_t len}`),
status codes, `turso_str_deinit`.

**Sync structs:** `turso_sync_database_config_t` (14 fields — authoritative order
from bindgen output, the Go reference is stale by two trailing fields):

```
path, remote_url, client_name              : const char*
long_poll_timeout_ms                       : int32
bootstrap_if_empty                         : bool
reserved_bytes                             : int32
partial_bootstrap_strategy_prefix          : int32
partial_bootstrap_strategy_query           : const char*
partial_bootstrap_segment_size             : size_t
partial_bootstrap_prefetch                 : bool
remote_encryption_key, remote_encryption_cipher : const char*
push_operations_threshold, pull_bytes_threshold : size_t
```

Plus `turso_sync_io_http_request_t {url, method, path, body : slice; headers : int32}`,
`turso_sync_io_http_header_t {key, value : slice}`,
`turso_sync_io_full_read_request_t {path : slice}`,
`turso_sync_io_full_write_request_t {path, content : slice}`,
`turso_sync_stats_t {7×int64; revision : slice}`.

**Enums:** `turso_sync_io_request_type_t {NONE=0, HTTP=1, FULL_READ=2, FULL_WRITE=3}`,
`turso_sync_operation_result_type_t {NONE=0, CONNECTION=1, CHANGES=2, STATS=3}`.

**Functions (28):**
- Lifecycle: `turso_sync_database_new`, `_open`, `_create`, `_connect`, `_stats`,
  `_checkpoint`, `_push_changes`, `_wait_changes`, `_apply_changes`, `_deinit`.
- Async op: `turso_sync_operation_resume`, `_result_kind`,
  `_result_extract_{connection,changes,stats}`, `_deinit`.
- IO queue: `turso_sync_database_io_take_item`, `_io_step_callbacks`,
  `_io_request_kind`, `_io_request_http`, `_io_request_http_header`,
  `_io_request_full_read`, `_io_request_full_write`, `_io_poison`, `_io_status`,
  `_io_push_buffer`, `_io_done`, `_io_item_deinit`, `turso_sync_changes_deinit`.

**Memory-safety contract (drives the design):**
- Slice memory (`turso_slice_ref_t`) returned from request/stats getters is valid
  only during the IO item / operation lifetime — **copy out immediately**.
- `turso_sync_changes_t` returned from `_result_extract_changes` is owned by the
  caller; it must be `_deinit`'d **or** passed to `_apply_changes` (which consumes
  it even on error). Never both.
- Error strings come from the shared `to_capi` mechanism; because each cdylib
  statically links its own Rust allocator, sync errors must be freed with the
  **sync library's** `turso_str_deinit` (resolved from `libturso_sync`), not the
  base library's. Verify the symbol is exported from the built cdylib; if absent,
  fall back to the base `turso_str_deinit` and note the risk.

## 3. Architecture (layered)

```
┌─ Sync high-level API: sync.jl  (separate @use-able module) ──────────┐
│  SyncDB · connect/pull/push/stats/checkpoint/close                   │
│  op driver (drive!) · IO pump (HTTP via jkroso/HTTP.jl + files)      │
│  @use "./main" (DB/Stmt) · @use "./sync_capi" (SC) · @use HTTP.jl    │
├─ Raw sync C bindings: sync_capi.jl  (module SC) ────────────────────┤
│  1:1 ccall wrappers of turso_sync.h · enums · structs · slice helper │
├─ Sync library resolution ───────────────────────────────────────────┤
│  const libturso_sync  (from deps/deps.jl, alongside libturso)        │
└─────────────────────────────────────────────────────────────────────┘

Base package (main.jl / capi.jl) — UNCHANGED except:
  · capi.jl: bind turso_statement_run_io
  · main.jl: io_pump field on DB (default nothing) + step!() helper that pumps
             on TURSO_IO; generic "wrap existing connection" DB constructor
```

The base package never references sync. `jkroso/HTTP.jl` and `libturso_sync` load
only when a user `@use`s the sync module — optionality is structural, no gating.

## 4. Base-package changes (inert hooks in `main.jl` / `capi.jl`)

1. **`capi.jl`**: add `statement_run_io(stmt) -> (StatusCode, err)` over
   `turso_statement_run_io` (drives a statement's own local IO on an async connection).
2. **`main.jl` — `DB`**: add field `io_pump::Union{Nothing,Function}` defaulting
   to `nothing`. When `nothing`, behavior is byte-for-byte unchanged (today's
   synchronous, `async_io=0` connections never return `TURSO_IO`).
3. **`main.jl` — `step!(stmt, db)` helper**: replaces the raw `C.statement_step`
   sites in `execute`, `iterate`, and `executescript`. Loop:
   ```
   loop:
     code, err = C.statement_step(stmt)
     if code == TURSO_IO:
       db.io_pump === nothing && check(code, err)   # unexpected on a sync-less DB
       db.io_pump()                                  # drain sync engine IO queue
       check(C.statement_run_io(stmt)...; ok=(OK, DONE))  # drive local IO
       continue
     return code, err
   ```
4. **`main.jl` — wrap-connection constructor**: an internal constructor that
   builds a `DB` around an already-open `turso_connection_t` (+ its owning sync
   db handle for lifetime) and an `io_pump`, rather than opening from a path.
   `close` on such a DB must **not** deinit the sync-owned database handle (the
   `SyncDB` owns it); only the connection is closed/deinit'd. Captured precisely:
   the wrap constructor records whether this `DB` owns `db.db` so `close` is correct.

## 5. High-level API (`sync.jl`)

```julia
sdb = SyncDB(path; remote_url, auth_token=nothing, namespace=nothing,
             client_name="turso-sync-julia", bootstrap_if_empty=true,
             long_poll_timeout_ms=0,
             experimental_features=nothing,
             # pass-through, no special API:
             partial_bootstrap_prefix=0, partial_bootstrap_query=nothing,
             partial_bootstrap_segment_size=0, partial_bootstrap_prefetch=false,
             remote_encryption_key=nothing, remote_encryption_cipher=nothing,
             push_operations_threshold=0, pull_bytes_threshold=0)

db = DBInterface.connect(sdb)   # returns a base DB (async conn + io_pump wired)
pull(sdb)::Bool                  # wait_changes → apply_changes; true if applied
push(sdb)                        # push local changes to remote
stats(sdb)::NamedTuple           # cdc_operations, wal sizes, times, bytes, revision
checkpoint(sdb)
close(sdb)                       # deinit sync db handle (after its connections close)
```

- `SyncDB` is a `mutable struct` holding: the `turso_sync_database_t` pointer, the
  derived `base_url` (`libsql://` normalized to `https://`), `auth_token`,
  `namespace`, the db path, an `@atomic closed::Bool`, and the set of live
  connections it produced (for orderly close). It is constructed with
  `turso_sync_database_new` then driven through `turso_sync_database_create`
  (open-or-create with bootstrap) before returning.
- `connect(sdb)` drives `turso_sync_database_connect` to a `CONNECTION` result,
  extracts the `turso_connection_t`, applies any busy timeout, and wraps it in a
  base `DB` whose `io_pump` is `() -> process_io_queue!(sdb)`.
- `finalizer`s mirror the base package: `close` is idempotent and finalizer-safe.

## 6. Data flow — the two loops

**Op driver — `drive!(sdb, op) -> (result_kind, op)`** (used by create/connect/
push/pull/stats/checkpoint):
```
loop:
  code = SC.operation_resume(op)            # check; throws on error code
  code == TURSO_DONE  -> return result_kind(op), op
  code == TURSO_IO    -> process_io_queue!(sdb); continue
  code == TURSO_OK    -> continue
```
Caller deinits `op` after extracting any result. `pull` chains two ops:
`wait_changes` → (if changes non-null) `apply_changes` (which consumes the changes
handle). Each op handle is deinit'd exactly once.

**IO pump — `process_io_queue!(sdb)`**: drain until empty, then step callbacks:
```
loop:
  item = SC.io_take_item(sdb)
  item == NULL -> break
  handle_io_item(sdb, item); SC.io_item_deinit(item)
SC.io_step_callbacks(sdb)
```

**`handle_io_item`** dispatches on `io_request_kind`:
- **HTTP**: read `http_request` + N headers (copy slices out). Build URL
  `base_url + path`. Construct `HTTP.Request{Symbol(method)}` with copied headers,
  add `Authorization: Bearer <token>` and a `User-Agent` default, set `Host` to
  `namespace.host` when a namespace is set. Use `write_body(req, body)` (low-level,
  **not** the throwing `GET`/`POST`) → `Response`. Report `io_status(resp.status)`
  (raw, including 4xx/5xx), then stream the body via `io_push_buffer` chunks, then
  `io_done`. On any exception: `io_poison(msg)` then `io_done`.
- **FULL_READ**: open file; missing file ⇒ just `io_done` (engine treats as empty).
  Otherwise push the bytes via `io_push_buffer` (chunked), `io_done`. Errors ⇒
  `io_poison` + `io_done`.
- **FULL_WRITE**: `mkpath(dirname)`, write to `path * ".tmp"`, atomic `mv` to
  `path`, `io_done`. Errors ⇒ `io_poison` + `io_done`.
- default: `io_done`.

No Julia exception ever crosses the C boundary inside the pump; failures are
reported to the engine via `io_poison`.

## 7. Native library build (`deps/build.jl`)

- Add `turso_sync_sdk_kit` to the existing release build:
  `cargo build --release --features fts -p turso_sdk_kit -p turso_sync_sdk_kit`.
- Copy `libturso_sync_sdk_kit.<dlext>` (Windows: `turso_sync_sdk_kit.dll`) to the
  scratch lib dir and append `const libturso_sync = "<abs path>"` to `deps.jl`.
- `sync_capi.jl` loads `libturso_sync` from `deps.jl` with the same `isfile`
  guard `capi.jl` uses — so `@use`-ing the sync module without a built lib fails
  fast with a clear "run `julia deps/build.jl`" message.
- Test-only: a helper builds the `tursodb` CLI binary
  (`cargo build --release -p turso_cli`, bin name `tursodb`) into the same scratch
  space, invoked only when the gated sync test runs (it is heavy).

## 8. Error handling

- Same `check(code, err)` discipline as the base package; sync error strings freed
  via `SC.take_error` using the sync library's `turso_str_deinit` (§2).
- Result-kind mismatches (e.g. `connect` not returning `CONNECTION`) throw a
  `TursoException`/`ArgumentError` with a clear message.
- IO failures inside the pump are reported to the engine via `io_poison`, never
  raised — the engine surfaces them as the operation's status on the next resume.
- `close(sdb)` is finalizer-safe (ignores deinit status, never throws) and must
  occur after its connections are closed; `SyncDB` tracks live connections and
  closes them first.

## 9. Package layout (additions)

```
sync_capi.jl     # module SC — raw turso_sync.h FFI; dlopens libturso_sync
sync.jl          # SyncDB + driver + IO pump; @use ./main, ./sync_capi, HTTP.jl
capi.jl          # +statement_run_io
main.jl          # +io_pump field, +step!() helper, +wrap-connection DB ctor
deps/build.jl    # +build turso_sync_sdk_kit; +write libturso_sync
test/test_sync.jl       # gated integration + pure-Julia marshalling unit tests
examples/06_sync.jl     # runnable usage example
```

Usage: `@use "github.com/jkroso/Turso.jl/sync" SyncDB pull push stats checkpoint`.

## 10. Concurrency

A `SyncDB` and the `DB`s it produces follow the base contract: **not** safe for
concurrent use across tasks/threads — serialize access yourself. The op driver and
IO pump run synchronously on the calling task. Long-poll `wait_changes` blocks the
calling task until the server responds (HTTP.jl has no client-side timeout), which
matches the reference driver.

## 11. Testing

1. **Pure-Julia unit tests** (no server): slice→bytes/string copy helper;
   `turso_sync_database_config_t` field marshalling (string kwargs → C pointers,
   ints/bools/sizes placed in the right fields); `libsql://`→`https://` URL
   normalization; URL join (`base + path`).
2. **Gated integration test** (`tursodb` + `libturso_sync` built): start
   `tursodb <serverdb> --sync-server 127.0.0.1:<port>` in the background; create a
   `SyncDB` against `http://127.0.0.1:<port>`; `connect`, `CREATE TABLE`, `INSERT`,
   `push`; a second `SyncDB` (fresh local path) `pull`s and sees the row; assert
   `stats` reflects activity. Skipped (not failed) when prerequisites are absent.

## 12. Success criteria

- `@use "…/Turso.jl/sync" SyncDB` loads and dlopens `libturso_sync`; base
  `@use "…/Turso.jl"` still loads with no HTTP/sync dependency.
- Against a local sync server: create → insert → push on client A, then pull on
  client B observes the row; `stats`/`checkpoint` succeed.
- `execute`, row iteration, and Tables.jl collection all work on a synced `DB`
  with no API differences from a local `DB`.
- The base package's existing test suite passes unchanged (the `step!`/`io_pump`
  hook is inert for non-sync DBs).
- No Julia exception crosses the C boundary; no double-free / leak of op, changes,
  or IO-item handles (each deinit'd exactly once; changes either deinit'd or consumed).
