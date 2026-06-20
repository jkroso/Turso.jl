# Turso.jl — a Julia wrapper around Turso (SQLite-compatible, in Rust) over its
# turso_sdk_kit C ABI. Loaded with Kip; each file under src/ is its own module.
#
#   @use "github.com/<you>/Turso.jl" DB transaction register_scalar_function
#   @use DBInterface: connect, execute

@use "./capi" => C
@use "./types" TursoException
@use "./db" DB
@use "./stmt" Stmt Query
@use "./meta" executescript changes
@use "./tables"
@use "./transaction" transaction
@use "./functions" register_scalar_function register_aggregate_function register_collation enable_load_extension load_extension

"Semantic version of the linked Turso native library."
turso_version() = C.turso_version()

export DB, TursoException, turso_version, executescript, changes, transaction,
       register_scalar_function, register_aggregate_function, register_collation,
       enable_load_extension, load_extension
