# Examples

Runnable demonstrations of Turso.jl (loaded with [Kip](https://github.com/jkroso/Kip.jl)).
Build the native library once (`julia deps/build.jl`), then run any example from the
package root:

```bash
julia examples/01_quickstart.jl
```

| File | Shows |
|------|-------|
| `01_quickstart.jl` | connect, create, insert with params, iterate/collect results, `lastrowid` |
| `02_parameters_and_types.jl` | positional + named params, value-type mapping, prepared-statement reuse |
| `03_tables_integration.jl` | Tables.jl `columntable` / `rowtable` |
| `04_transactions.jl` | `Turso.transaction` commit and rollback-on-error |
| `05_custom_functions.jl` | custom scalar function, aggregate, and collation |
| `06_sync.jl` | replicate a local database against a Turso Cloud remote (requires the sync native library + a remote URL/token) |
