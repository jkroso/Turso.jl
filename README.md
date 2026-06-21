# Turso.jl

A Julia wrapper around [Turso](https://github.com/tursodatabase/turso), an in-process,
SQLite-compatible database written in Rust. Implements `DBInterface.jl` and `Tables.jl`,
mirroring `SQLite.jl`.

> **Loaded with [Kip](https://github.com/jkroso/Kip.jl)** — no `Project.toml`, no
> `module` wrappers. The library is `main.jl` (the high-level API) plus `capi.jl`
> (the raw C ABI); dependencies are pulled in with `@use`.
>
> **Build requirement (v1):** the native `turso_sdk_kit` C library is compiled from
> source, so a Rust toolchain (`cargo`) must be installed. A prebuilt JLL is planned.
> Native library pinned to Turso `v0.7.0-pre.10`. After cloning, run
> `julia deps/build.jl` once to compile it.

## Quick start

```julia
using Kip
@use "github.com/<your-fork>/Turso.jl" => Turso   # or a local checkout: @use "./main.jl" => Turso
@use DBInterface
@use Tables

db = DBInterface.connect(Turso.DB, ":memory:")          # or a file path
DBInterface.execute(db, "CREATE TABLE person (id INTEGER, name TEXT)")
DBInterface.execute(db, "INSERT INTO person VALUES (?, ?)", (1, "Ada"))

for row in DBInterface.execute(db, "SELECT id, name FROM person")
    println(row.id, " => ", row.name)
end

Tables.columntable(DBInterface.execute(db, "SELECT * FROM person"))   # NamedTuple of cols

Turso.transaction(db) do
    DBInterface.execute(db, "INSERT INTO person VALUES (?, ?)", (2, "Alan"))
end

Turso.register_scalar_function(db, "shout", s -> uppercase(s); nargs=1)
only(collect(DBInterface.execute(db, "SELECT shout('hi') AS y"))).y     # "HI"

close(db)
```

## Sync (experimental)

Turso's optional sync feature replicates a local database against a Turso Cloud
remote. It lives in a separate module backed by a second native library
(`libturso_sync`, built by `deps/build.jl`) and depends on `jkroso/HTTP.jl`:

```julia
@use "github.com/jkroso/Turso.jl/sync" SyncDB pull push
@use DBInterface: connect, execute

sdb = SyncDB("local.db"; remote_url="libsql://<db>.turso.io", auth_token=ENV["TURSO_TOKEN"])
db  = connect(sdb)
execute(db, "INSERT INTO t VALUES (1)")
push(sdb)   # local → remote
pull(sdb)   # remote → local
```

The base package has no sync or HTTP dependency; both load only when you
`@use` the sync module.

## API reference

### Connection

```julia
db = DBInterface.connect(Turso.DB, path)            # path may be ":memory:"
db = Turso.DB(path; vfs=nothing, experimental_features=nothing, busy_timeout=nothing)
close(db)
```

### Execute

```julia
result = DBInterface.execute(db, sql)               # returns iterable Query of NamedTuples
result = DBInterface.execute(db, sql, params)       # positional: Vector/Tuple; named: NamedTuple/Dict
```

### Metadata

```julia
DBInterface.lastrowid(db)   # rowid of the last INSERT
Turso.changes(db)           # number of rows changed by the last DML statement
Turso.executescript(db, sql) # execute multiple semicolon-separated statements
```

### Tables.jl integration

```julia
Tables.columntable(result)  # NamedTuple of column vectors
Tables.rowtable(result)     # Vector of NamedTuples
```

### Transactions

```julia
Turso.transaction(db) do
    # statements inside a BEGIN / COMMIT block; ROLLBACK on exception
end
```

### Custom functions

```julia
# Scalar
Turso.register_scalar_function(db, "name", f; nargs=-1, deterministic=false)

# Aggregate
Turso.register_aggregate_function(db, "name";
    init  = () -> initial_state,
    step  = (state, args...) -> new_state,
    final = state -> result,
    nargs = -1)

# Collation
Turso.register_collation(db, "name", (a, b) -> cmp(a, b))
```

### Extensions

```julia
Turso.enable_load_extension(db, true)
Turso.load_extension(db, "/path/to/extension")
```

## Full-Text Search (FTS)

The native library is compiled with `--features fts`, which links in
[tantivy](https://github.com/quickwit-oss/tantivy) and enables Turso's
`USING fts` index method. Open a database with
`experimental_features="index_method"` to use it:

```julia
db = Turso.DB(":memory:"; experimental_features="index_method")
DBInterface.execute(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT)")
DBInterface.execute(db, "INSERT INTO t(name) VALUES ('Copper Pipe')")
DBInterface.execute(db, "CREATE INDEX ix ON t USING fts(name) WITH (tokenizer=\"ngram\")")
collect(DBInterface.execute(db, "SELECT 1 FROM t WHERE fts_match(name, 'Copper')"))
```

The `fts` feature adds tantivy to the build (~1.5 min first compile; incremental
rebuilds are fast). Omitting `--features fts` from the cargo invocation produces a
smaller library but `CREATE INDEX … USING fts` will fail with "unknown module name
'fts'".

## Limitations (v0.1.0)

1. **Synchronous mode only** — async I/O is not exposed.
2. **Single-threaded connection** — a `DB` must not be shared across threads or tasks concurrently; serialize access yourself.
3. **No busy-timeout/retry in `transaction`** — a `BUSY` or `BUSY_SNAPSHOT` error under concurrent writers surfaces as a `TursoException` rather than being retried automatically.
4. **Rust toolchain required at build time** — until a prebuilt JLL is published, `cargo` must be available to compile the native library.

## Installation

Loaded with [Kip](https://github.com/jkroso/Kip.jl). Add `using Kip` to your
`~/.julia/config/startup.jl`, then reference the package by URL or local path:

```julia
@use "github.com/<your-fork>/Turso.jl" => Turso   # or: @use "./path/to/Turso.jl/main.jl" => Turso
```

A Rust toolchain is required to build the native library (until a prebuilt JLL is
published). Install it from <https://rustup.rs/>, then build the library once:

```bash
julia deps/build.jl
```
