# Turso.jl — Design Spec

**Date:** 2026-06-20
**Status:** Approved (pending written-spec review)

## 1. Purpose

A full-featured, idiomatic Julia wrapper around [Turso](https://github.com/tursodatabase/turso) — an in-process, SQLite-compatible SQL database written in Rust. The package targets registry-quality: it implements the standard `DBInterface.jl` and `Tables.jl` contracts and mirrors the well-established `SQLite.jl` API so it is near drop-in for existing Julia users.

### Scope (v1)

In scope:
- Connect to file-backed and `:memory:` databases.
- Execute SQL; prepared statements with positional **and** named parameter binding.
- Typed result reading; `Tables.jl` result source.
- Transactions (commit / rollback) with a busy-timeout-aware retry helper.
- `DBInterface.jl` integration.
- Custom **scalar** and **aggregate** SQL functions written in Julia; custom **collations**.
- Native extension loading.
- Robust error handling and deterministic resource cleanup.

Out of scope (v1, deferred):
- Async / `io_uring` execution mode (`async_io = 0` everywhere — synchronous only).
- Multiple connections per `DB` object.
- `Dates` / decimal / vector-search convenience helpers (raw SQL still works).
- Cross-platform prebuilt binaries via a registered JLL (planned follow-up; see §9).

## 2. Foundation: Turso's C API

Turso ships a complete, documented C ABI in its `sdk-kit/` crate (`turso_sdk_kit`, `crate-type = ["lib", "cdylib", "staticlib"]`). The authoritative header is `sdk-kit/turso.h`. Turso's own Go (via purego) and .NET (via P/Invoke) bindings consume this same surface. Julia `ccall`s into the cdylib directly — **no Rust shim of our own is required.**

Relevant C surface (from `turso.h`):
- **Lifecycle:** `turso_setup`, `turso_database_new`, `turso_database_open`, `turso_database_connect`, `turso_database_deinit`, `turso_connection_close`, `turso_connection_deinit`, `turso_str_deinit`.
- **Connection:** `turso_connection_set_busy_timeout_ms`, `turso_connection_get_autocommit`, `turso_connection_last_insert_rowid`, `turso_connection_prepare_single`, `turso_connection_prepare_first`.
- **Statement exec:** `turso_statement_execute`, `turso_statement_step`, `turso_statement_reset`, `turso_statement_finalize`, `turso_statement_deinit`, `turso_statement_n_change`.
- **Columns:** `turso_statement_column_count`, `turso_statement_column_name`, `turso_statement_column_decltype` (+ richer type-info getters).
- **Row values:** `turso_statement_row_value_kind`, `turso_statement_row_value_int`, `turso_statement_row_value_double`, `turso_statement_row_value_bytes_ptr`, `turso_statement_row_value_bytes_count`.
- **Params:** `turso_statement_parameters_count`, `turso_statement_named_position`, `turso_statement_parameter_name`, `turso_statement_bind_positional_{null,int,double,text,blob}`.
- **Custom funcs / collations / extensions:** `turso_connection_register_scalar_function`, `turso_connection_register_aggregate_function`, `turso_connection_unregister_function`, `turso_connection_register_collation`, `turso_connection_unregister_collation`, `turso_connection_enable_load_extension`, `turso_connection_load_extension`.
- **Misc:** `turso_version`.

Status codes (`turso_status_code_t`): `OK=0`, `DONE=1`, `ROW=2`, `IO=3`, `BUSY=4`, `INTERRUPT=5`, `BUSY_SNAPSHOT=6`, `ERROR=127`, `MISUSE=128`, `CONSTRAINT=129`, `READONLY=130`, `DATABASE_FULL=131`, `NOTADB=132`, `CORRUPT=133`, `IOERR=134`.

Value types (`turso_type_t`): `UNKNOWN=0`, `INTEGER=1`, `REAL=2`, `TEXT=3`, `BLOB=4`, `NULL=5`.

**Memory-safety contract (drives the design):**
- `turso_statement_row_value_bytes_ptr` returns memory valid **only until the next statement operation** (`step`/`reset`/`finalize`). TEXT/BLOB values must be **copied immediately** into Julia-owned memory.
- C strings returned by `turso_statement_column_name`/`_decltype`/etc. are Turso-allocated and must be freed with `turso_str_deinit`.
- A connection must be used **exclusively** (no concurrent access). The database handle is `Send`.

## 3. Architecture (layered)

```
┌─ High-level API (mirrors SQLite.jl) ─────────────────────────┐
│  DB, Stmt, Query, TursoException, transaction, type convert  │
│  DBInterface.jl methods · Tables.jl source · custom funcs    │
├─ Raw C bindings: Turso.C ────────────────────────────────────┤
│  1:1 ccall wrappers of turso.h · status/type enums · structs │
├─ Library resolution ─────────────────────────────────────────┤
│  const libturso  (from deps/deps.jl; JLL-swappable)          │
└─ turso_sdk_kit cdylib  (cargo build, pinned Turso rev) ──────┘
```

### Core components

| Component | Wraps | Responsibility |
|---|---|---|
| `Turso.DB` | `turso_database_t*` + `turso_connection_t*` | open+connect, lifecycle, registered-function roots, atomic `closed` flag (see §11 — no lock) |
| `Turso.Stmt` | `turso_statement_t*` | prepared statement; holds bound TEXT/BLOB buffers alive; reset/reuse; finalize/deinit |
| `Turso.Query` | a `Stmt` + cursor state + column metadata | `Tables.jl` row source; eagerly copies each row before pointers invalidate |
| `Turso.TursoException` | status code + message | raised on any non-OK status; frees the C error string |

**Connection model:** `Turso.DB` bundles a database handle and a single connection (SQLite.jl style). One `DB` = one connection. Multiple connections per database are a future extension.

## 4. Value-type mapping

| Turso type | Julia (read) | Julia (bind) |
|---|---|---|
| `INTEGER` | `Int64` | `Integer` → `Int64`; `Bool` → 0/1 |
| `REAL` | `Float64` | `Real` → `Float64` |
| `TEXT` | `String` | `AbstractString` |
| `BLOB` | `Vector{UInt8}` | `AbstractVector{UInt8}` |
| `NULL` | `missing` | `missing` / `nothing` |

Unsupported bind types raise a `TursoException`-adjacent `ArgumentError` suggesting explicit conversion. The type set is intentionally tight for v1.

## 5. Data flow

**Connect.** `DBInterface.connect(Turso.DB, path=":memory:"; vfs=nothing, experimental_features=nothing, busy_timeout=nothing)`:
1. One-time global `turso_setup` (logger + log level), invoked lazily from the module `__init__` (idempotent guard).
2. `turso_database_new(config)` → `turso_database_open` → `turso_database_connect`.
3. Optional `turso_connection_set_busy_timeout_ms`.
4. A finalizer plus explicit `DBInterface.close!`/`Base.close` deinit the connection then the database, guarded by a `closed::Bool` flag to prevent double-free.

**Execute.** `DBInterface.execute(db, sql, [params])`:
1. `turso_connection_prepare_single(sql)` → `Stmt`.
2. Bind params (if any).
3. Return a `Query` (a lazy cursor). DDL/DML with no result columns simply `step` to `DONE`.
4. `DBInterface.lastrowid(db)` → `turso_connection_last_insert_rowid`; change counts via `turso_statement_n_change`.
5. Multi-statement strings are handled by a `Turso.executescript`-style path over `turso_connection_prepare_first` (parse → execute → advance `tail_idx` → repeat).

**Bind.** Positional from `Vector`/`Tuple` (1-based positions). Named from `NamedTuple`/`Dict` via `turso_statement_named_position(name)` → `bind_positional_*`. Bound TEXT/BLOB buffers are retained inside the `Stmt` so they outlive the C call.

**Iterate.** `turso_statement_step` → on `ROW`, for each column dispatch on `turso_statement_row_value_kind` to int/double/copied-bytes, building one Julia row; on `DONE`, stop. `turso_statement_reset` prepares the statement for reuse.

## 6. Error handling

Every C call returning `turso_status_code_t` is passed a `Ref{Ptr{Cchar}}` as `error_opt_out`. The Julia wrapper checks the returned status; on anything other than `OK`/`DONE`/`ROW` it reads the message (if non-null), builds `TursoException(code, message)`, frees the C string with `turso_str_deinit`, and `throw`s. Status codes are exposed as a documented `@enum`. `BUSY` / `BUSY_SNAPSHOT` are surfaced to a busy-timeout-aware retry helper used by `transaction`.

## 7. Custom functions, collations, extensions

**Context-registry pattern** (required because a Julia C-function pointer cannot close over a runtime Julia value):
- A module-level registry maps an integer key → the Julia callable / aggregate spec. The key is passed to Turso as the C `context` (`uintptr_t`).
- One `@cfunction` trampoline per callback kind (scalar; aggregate init/step/final; collation) performs the registry lookup and marshals `turso_value_t` ↔ Julia.
- Returned values are heap-allocated by us and freed via the `value_destructor` Turso invokes after copying; per-registration cleanup uses the `context_destructor`.
- The owning `DB` roots all registered callables (GC-safe) and unregisters them on close.
- Sync execution guarantees trampolines run on the caller's thread — no cross-thread `@cfunction` hazard.

**API:**
- `Turso.register_scalar_function(db, name, f; nargs=-1, deterministic=false)`
- `Turso.register_aggregate_function(db, name; init, step, final, nargs=-1)`
- `Turso.register_collation(db, name, cmp)`
- `Turso.enable_load_extension(db, enabled=true)` / `Turso.load_extension(db, path)`

## 8. Tables.jl integration

`Query` implements `Tables.istable`, `Tables.rows`, and `Tables.schema`. Rows are materialized eagerly per `step` (values copied out before the row pointers invalidate), so results feed `columntable`, `rowtable`, or a `DataFrame` exactly as with `SQLite.jl`. `Tables.schema` is derived from `column_count` + `column_name` + declared types.

## 9. Native library build (hybrid)

- `deps/build.jl` checks out the pinned Turso rev and runs `cargo build --release -p turso_sdk_kit`, caching the resulting `libturso_sdk_kit.{dylib,so,dll}` (via `Scratch.jl`), then writes `deps/deps.jl` defining `const libturso = "<abs path>"`.
- **Pinned rev:** `v0.7.0-pre.10` (latest tag as of 2026-06-20; Turso is pre-1.0, so the pin will need periodic bumping). Building this exact rev keeps `turso.h` and the binary in sync.
- All `ccall`s reference the single `libturso` constant, so switching to a registered `turso_sdk_kit_jll` later is a one-line change in `src/libturso.jl`.
- Requires a Rust toolchain at build time (confirmed locally: `cargo 1.96.0`). Julia confirmed at `1.12.6`.

## 10. Package layout

```
Turso.jl/
  Project.toml          # deps: DBInterface, Tables, Scratch, Libdl
  src/
    Turso.jl            # module root, __init__ (turso_setup), includes
    libturso.jl         # resolves const libturso (deps.jl → JLL later)
    capi.jl             # Layer 1: raw ccalls, enums, structs (mirrors turso.h)
    types.jl            # DB, Stmt, Query, TursoException, conversions
    api.jl              # connect/execute/prepare/bind/transaction/close
    dbinterface.jl      # DBInterface.jl methods
    tables.jl           # Tables.jl source
    functions.jl        # custom scalar/aggregate/collation + extensions
  deps/
    build.jl            # cargo build pinned Turso rev → cdylib → deps.jl
  test/runtests.jl
  README.md
```

## 11. Concurrency

A connection must be used exclusively. A `Turso.DB` wraps exactly one Turso connection, and that connection must **not** be used concurrently from multiple threads or tasks — serializing access is the caller's responsibility. This mirrors Turso's own C contract ("the connection must be used exclusively and can't be accessed concurrently") and matches `SQLite.jl`'s stance. A connection pool is future work.

> **Revised during implementation (final review).** The original design had `Turso.DB` hold a `ReentrantLock` to "serialize statement operations." That was dropped: a lock cannot be held cleanly across the package's lazily-iterated `Query` cursors (it would need to span the entire prepare→iterate→finalize lifetime), so a partial lock would imply a thread-safety guarantee it does not actually provide. v0.1.0 instead documents the single-threaded/caller-responsibility contract explicitly (see the README "Limitations" section). The `DB` struct holds no lock field.

## 12. Testing

All against an in-memory DB unless noted:
- **Lifecycle:** connect/close; double-close is safe; `:memory:` and a temp-file DB.
- **Types round-trip:** `Int64` / `Float64` / `String` / `Vector{UInt8}` / `NULL`↔`missing`.
- **Params:** positional (`Vector`/`Tuple`), named (`NamedTuple`/`Dict`), reuse via `reset`.
- **CRUD + meta:** create/insert/select/update/delete, `last_insert_rowid`, change count, multi-statement script.
- **Transactions:** commit, rollback, error path; busy/retry helper.
- **Errors:** syntax error and constraint violation surface as `TursoException` with a message.
- **Tables.jl:** `columntable` / `rowtable` round-trip (no `DataFrames` dependency — tested via Tables.jl built-in sinks).
- **Custom funcs:** a scalar (e.g. `julia_add`), an aggregate (e.g. `julia_sum`), a collation; an extension-load test guarded/skipped if no sample extension is available.

CI targets macOS first (development platform); Linux/Windows documented as follow-up.

## 13. Success criteria

`]test Turso` passes on macOS with the cargo-built library, and a user can: `connect` to a database, run parameterized queries, pull results into a `Tables.jl` sink, register a Julia SQL function, and use transactions — through an API shaped like `SQLite.jl`.
