# Turso.jl — a Julia wrapper around Turso (a SQLite-compatible database written
# in Rust) over its turso_sdk_kit C ABI. Implements DBInterface.jl and Tables.jl,
# mirroring SQLite.jl. Loaded with Kip; the raw C layer lives in capi.jl.
#
#   @use "github.com/<you>/Turso.jl" DB transaction register_scalar_function
#   @use DBInterface: connect, execute

@use "./capi" => C
@use DBInterface
@use Tables

# --- Errors --------------------------------------------------------------------

struct TursoException <: Exception
  code::C.StatusCode
  msg::Union{String,Nothing}
end

function Base.showerror(io::IO, e::TursoException)
  print(io, "TursoException(", e.code, ")")
  e.msg === nothing || print(io, ": ", e.msg)
end

"""
    check(code, errptr; ok=(C.TURSO_OK,)) -> code

Return `code` when it is in `ok`; otherwise consume/free `errptr` and throw a
`TursoException`.
"""
function check(code::C.StatusCode, errptr::Ptr{Cchar}; ok=(C.TURSO_OK,))
  code in ok && return code
  throw(TursoException(code, C.take_error(errptr)))
end

# Registries rooting Julia callables registered as SQL scalar/aggregate functions
# and collations, so they survive GC while a connection references them. Keyed by
# a monotonically increasing integer passed to the C side as `context`.
const SCALAR_REGISTRY = Dict{Int,Any}()
const REG_COUNTER = Ref{Int}(0)
next_key() = (REG_COUNTER[] += 1; REG_COUNTER[])

const AGG_SPECS = Dict{Int,NamedTuple{(:init,:step,:final),Tuple{Any,Any,Any}}}()
# Entries are removed only by the aggregate `final` trampoline; an aggregation
# aborted before `final` (query error/interrupt) leaks its entry and its malloc'd
# ctx — `close` does NOT reclaim AGG_STATES. Known v0.1.0 limitation.
const AGG_STATES = Dict{Ptr{Cvoid},Any}()
const COLLATION_REGISTRY = Dict{Int,Any}()

# --- Connection ----------------------------------------------------------------

# A DB wraps one Turso connection which must NOT be used concurrently from
# multiple threads/tasks — serialize access yourself (this mirrors Turso's C
# contract and SQLite.jl).
mutable struct DB <: DBInterface.Connection
  db::Ptr{Cvoid}
  conn::Ptr{Cvoid}
  @atomic closed::Bool
  path::String
  scalars::Dict{Int,Any}
  aggregates::Dict{Int,Any}
  collations::Dict{Int,Any}
  last_changes::Int64
  io_pump::Union{Nothing,Function}
  owns_db::Bool

  function DB(path::AbstractString=":memory:";
              vfs=nothing, experimental_features=nothing, busy_timeout=nothing)
    code, dbp, err = C.database_new(String(path); vfs, experimental_features)
    check(code, err)
    code, err = C.database_open(dbp)
    try
      check(code, err)
    catch
      C.database_deinit(dbp); rethrow()
    end
    code, conn, err = C.database_connect(dbp)
    try
      check(code, err)
    catch
      C.database_deinit(dbp); rethrow()
    end
    busy_timeout === nothing || C.set_busy_timeout_ms(conn, busy_timeout)
    d = new(dbp, conn, false, String(path),
            Dict{Int,Any}(), Dict{Int,Any}(), Dict{Int,Any}(), 0, nothing, true)
    finalizer(close, d)
    d
  end

  # Wrap an already-open connection (e.g. from the sync engine). This DB does
  # NOT own the database handle — `close` will not deinit it; the owner does.
  function DB(conn::Ptr{Cvoid}, path::AbstractString,
              io_pump::Union{Nothing,Function}; busy_timeout=nothing)
    busy_timeout === nothing || C.set_busy_timeout_ms(conn, busy_timeout)
    d = new(C_NULL, conn, false, String(path),
            Dict{Int,Any}(), Dict{Int,Any}(), Dict{Int,Any}(), 0, io_pump, false)
    finalizer(close, d)
    d
  end
end

Base.isopen(d::DB) = !(@atomic d.closed)

function Base.close(d::DB)
  (@atomicswap d.closed = true) && return d
  for (key, nm) in d.scalars
    try C.unregister_function(d.conn, nm) catch end
    delete!(SCALAR_REGISTRY, key)
  end
  empty!(d.scalars)
  for (key, nm) in d.aggregates
    try C.unregister_function(d.conn, nm) catch end
    delete!(AGG_SPECS, key)
  end
  empty!(d.aggregates)
  for (key, nm) in d.collations
    try C.unregister_collation(d.conn, nm) catch end
    delete!(COLLATION_REGISTRY, key)
  end
  empty!(d.collations)
  C.connection_close(d.conn)   # ignore status — must not throw in finalizer
  C.connection_deinit(d.conn)
  d.owns_db && d.db != C_NULL && C.database_deinit(d.db)
  d.conn = C_NULL
  d.db = C_NULL
  d
end

# The live connection pointer (throws if the DB is closed).
connptr(d::DB) = (@atomic d.closed) ? throw(ArgumentError("DB is closed")) : d.conn

DBInterface.connect(::Type{DB}, path::AbstractString=":memory:"; kw...) = DB(path; kw...)
DBInterface.close!(d::DB) = close(d)

# --- Statements + binding ------------------------------------------------------

mutable struct Stmt
  db::DB
  ptr::Ptr{Cvoid}
  sql::String
  closed::Bool
  binds::Vector{Any}  # retains TEXT/BLOB buffers passed to C
end

function DBInterface.prepare(db::DB, sql::AbstractString)
  code, ptr, err = C.prepare_single(connptr(db), String(sql))
  check(code, err)
  s = Stmt(db, ptr, String(sql), false, Any[])
  finalizer(close, s)
  s
end

function Base.close(s::Stmt)
  s.closed && return s
  s.closed = true
  C.statement_finalize(s.ptr)
  C.statement_deinit(s.ptr)
  s.ptr = C_NULL
  empty!(s.binds)
  s
end

column_names(s::Stmt) =
  map(i -> Symbol(something(C.column_name(s.ptr, i), "col$(i+1)")), 0:C.column_count(s.ptr)-1)

function readcell(s::Stmt, i0::Integer)
  k = C.row_value_kind(s.ptr, i0)
  if k == C.TURSO_TYPE_INTEGER
    C.row_value_int(s.ptr, i0)
  elseif k == C.TURSO_TYPE_REAL
    C.row_value_double(s.ptr, i0)
  elseif k == C.TURSO_TYPE_TEXT
    bytes = C.row_value_bytes(s.ptr, i0)
    bytes === nothing ? "" : String(bytes)
  elseif k == C.TURSO_TYPE_BLOB
    bytes = C.row_value_bytes(s.ptr, i0)
    bytes === nothing ? UInt8[] : bytes
  else
    missing
  end
end

reset!(s::Stmt) = (check(C.statement_reset(s.ptr)...; ok=(C.TURSO_OK, C.TURSO_DONE)); empty!(s.binds); s)

# Lightweight status check for bind ccalls (no error-message out-param).
checkbind(code::Cint) = C.StatusCode(code) == C.TURSO_OK ||
  throw(TursoException(C.StatusCode(code), "bind failed"))

# Bind positions are 1-based.
bind!(s::Stmt, pos::Integer, ::Union{Nothing,Missing}) = checkbind(C.bind_null(s.ptr, pos))
bind!(s::Stmt, pos::Integer, v::Bool) = bind!(s, pos, Int64(v))
bind!(s::Stmt, pos::Integer, v::Integer) = checkbind(C.bind_int(s.ptr, pos, Int64(v)))
bind!(s::Stmt, pos::Integer, v::Real) = checkbind(C.bind_double(s.ptr, pos, Float64(v)))

function bind!(s::Stmt, pos::Integer, v::AbstractString)
  buf = Vector{UInt8}(codeunits(String(v)))
  push!(s.binds, buf)
  checkbind(GC.@preserve buf C.bind_text(s.ptr, pos, pointer(buf), length(buf)))
end

function bind!(s::Stmt, pos::Integer, v::AbstractVector{UInt8})
  buf = Vector{UInt8}(v)
  push!(s.binds, buf)
  checkbind(GC.@preserve buf C.bind_blob(s.ptr, pos, pointer(buf), length(buf)))
end

bind!(s::Stmt, pos::Integer, v) =
  throw(ArgumentError("cannot bind $(typeof(v)); convert to Int64/Float64/String/Vector{UInt8}/missing"))

# Resolve a named parameter, trying the ":name", "@name", "\$name" sigils.
function named_position(s::Stmt, name::AbstractString)
  for pre in (":", "@", "\$")
    pos = C.named_position(s.ptr, pre * name)
    pos > 0 && return Int(pos)
  end
  -1
end

bindall!(s::Stmt, ::Tuple{}) = nothing
function bindall!(s::Stmt, params::Union{Tuple,AbstractVector})
  for (i, v) in enumerate(params)
    bind!(s, i, v)
  end
end
function bindall!(s::Stmt, params::Union{NamedTuple,AbstractDict})
  for (k, v) in pairs(params)
    name = string(k)
    pos = named_position(s, name)
    pos > 0 || throw(ArgumentError("no such named parameter: $name"))
    bind!(s, pos, v)
  end
end

# --- Execution + row iteration -------------------------------------------------

mutable struct Query
  stmt::Stmt
  names::Vector{Symbol}
  ncol::Int
  status::C.StatusCode  # status of the most recent step (ROW or DONE)
end

# Step a statement to its next ROW/DONE. On an async (synced) connection a step
# can return TURSO_IO: pump the sync engine's IO queue, drive the statement's own
# local IO, then re-step. For synchronous connections `io_pump === nothing` and
# TURSO_IO never occurs, so this is a single step.
function step!(stmt::Ptr{Cvoid}, db::DB)
  while true
    code, err = C.statement_step(stmt)
    if code == C.TURSO_IO
      db.io_pump === nothing && check(code, err)   # unexpected here → raise
      db.io_pump()
      check(C.statement_run_io(stmt)...; ok=(C.TURSO_OK, C.TURSO_DONE))
      continue
    end
    return code, err
  end
end

function DBInterface.execute(s::Stmt, params=())
  reset!(s)
  bindall!(s, params)
  names = column_names(s)
  ncol  = C.column_count(s.ptr)
  code, err = step!(s.ptr, s.db)  # eager first step: runs DDL/DML, fetches first row
  (code == C.TURSO_ROW || code == C.TURSO_DONE) || check(code, err)
  s.db.last_changes = C.statement_n_change(s.ptr)
  Query(s, names, ncol, code)
end

DBInterface.execute(db::DB, sql::AbstractString, params=()) =
  DBInterface.execute(DBInterface.prepare(db, sql), params)

# advance=false on the first call (use the eager status); true thereafter (step before reading).
function Base.iterate(q::Query, advance::Bool=false)
  if advance
    code, err = step!(q.stmt.ptr, q.stmt.db)
    (code == C.TURSO_ROW || code == C.TURSO_DONE) || check(code, err)
    q.status = code
  end
  q.status == C.TURSO_DONE && return nothing
  vals = ntuple(j -> readcell(q.stmt, j-1), q.ncol)
  (NamedTuple{Tuple(q.names)}(vals), true)
end

Base.IteratorSize(::Type{Query}) = Base.SizeUnknown()
Base.eltype(::Type{Query}) = NamedTuple

Base.close(q::Query) = close(q.stmt)
DBInterface.close!(q::Query) = close(q.stmt)

# --- Tables.jl source ----------------------------------------------------------

Tables.istable(::Type{Query}) = true
Tables.rowaccess(::Type{Query}) = true
Tables.rows(q::Query) = q
Tables.schema(::Query) = nothing   # dynamic typing → let sinks infer column types from the rows

# --- Metadata + multi-statement scripts ----------------------------------------

DBInterface.lastrowid(db::DB) = C.last_insert_rowid(connptr(db))

"Row modifications made by the most recently executed statement on `db`."
changes(db::DB) = db.last_changes

"""
    executescript(db, sql) -> db

Execute every `;`-separated statement in `sql`.
"""
function executescript(db::DB, sql::AbstractString)
  conn = connptr(db)
  remaining = String(sql)
  while !isempty(strip(remaining))
    code, stmt, tail, err = C.prepare_first(conn, remaining)
    check(code, err)
    stmt == C_NULL && break
    try
      if tail != 0
        while true
          c, e = step!(stmt, db)
          c == C.TURSO_DONE && break
          c == C.TURSO_ROW && continue
          check(c, e)
        end
        db.last_changes = C.statement_n_change(stmt)
      end
    finally
      C.statement_finalize(stmt)
      C.statement_deinit(stmt)
    end
    tail == 0 && break
    remaining = remaining[nextind(remaining, 0, tail + 1):end]
  end
  return db
end

# --- Transactions --------------------------------------------------------------

"""
    transaction(f, db) -> f()

Run `f` inside a transaction: `COMMIT` on success (returning `f()`'s value),
`ROLLBACK` and rethrow on error.
"""
function transaction(f, db::DB)
  DBInterface.execute(db, "BEGIN")
  try
    result = f()
    DBInterface.execute(db, "COMMIT")
    return result
  catch
    try
      DBInterface.execute(db, "ROLLBACK")
    catch rollback_err
      @warn "ROLLBACK failed; original error will be rethrown" exception=rollback_err
    end
    rethrow()
  end
end

DBInterface.transaction(f, db::DB) = transaction(f, db)

# --- Custom scalar / aggregate functions + collations --------------------------
#
# Each Julia callable is registered via a @cfunction trampoline. Safety contract:
#  - a trampoline never lets a Julia exception unwind across the C boundary;
#  - TEXT/BLOB return values are malloc'd and freed by `value_destructor` after
#    Turso copies them out;
#  - `db.scalars/aggregates/collations` root the callables for the connection's
#    lifetime; `close` unregisters and drops the registry slots.

# Read one argument value into a Julia value.
function read_arg(v::C.turso_value_t)
  t = v.value_type
  if t == Cint(Int(C.EXT_INTEGER))
    return v.payload
  elseif t == Cint(Int(C.EXT_FLOAT))
    return reinterpret(Float64, v.payload)
  elseif t == Cint(Int(C.EXT_TEXT))
    tp = reinterpret(Ptr{C.turso_extension_text_t}, reinterpret(UInt64, v.payload))
    tx = unsafe_load(tp)
    return unsafe_string(tx.text, Int(tx.len))
  elseif t == Cint(Int(C.EXT_BLOB))
    bp = reinterpret(Ptr{C.turso_extension_blob_t}, reinterpret(UInt64, v.payload))
    bl = unsafe_load(bp)
    out = Vector{UInt8}(undef, Int(bl.size))
    bl.size > 0 && unsafe_copyto!(pointer(out), bl.data, Int(bl.size))
    return out
  else
    return missing
  end
end

# Build a return turso_value_t from a Julia value. TEXT/BLOB are malloc'd and
# freed by `value_destructor` (invoked by Turso after it copies the result).
function make_ret(x)
  if x === nothing || x === missing
    return C.value_null()
  elseif x isa Bool
    return C.value_int(Int64(x))
  elseif x isa Integer
    return C.value_int(Int64(x))
  elseif x isa Real
    return C.value_float(Float64(x))
  elseif x isa AbstractString
    bytes = codeunits(String(x))
    n = length(bytes)
    buf = Ptr{UInt8}(Libc.malloc(max(n, 1)))
    n > 0 && unsafe_copyto!(buf, pointer(bytes), n)
    tptr = Ptr{C.turso_extension_text_t}(Libc.malloc(sizeof(C.turso_extension_text_t)))
    unsafe_store!(tptr, C.turso_extension_text_t(Cint(0), buf, UInt32(n)))
    return C.value_ptr(C.EXT_TEXT, tptr)
  elseif x isa AbstractVector{UInt8}
    n = length(x)
    buf = Ptr{UInt8}(Libc.malloc(max(n, 1)))
    n > 0 && unsafe_copyto!(buf, pointer(x), n)
    bptr = Ptr{C.turso_extension_blob_t}(Libc.malloc(sizeof(C.turso_extension_blob_t)))
    unsafe_store!(bptr, C.turso_extension_blob_t(buf, UInt64(n)))
    return C.value_ptr(C.EXT_BLOB, bptr)
  else
    return C.value_null()   # unsupported return → NULL (avoid throwing across C)
  end
end

# Frees TEXT/BLOB payloads we malloc'd in make_ret, after Turso copied them.
function value_destructor(resultptr::Ptr{C.turso_value_t})::Cvoid
  v = unsafe_load(resultptr)
  t = v.value_type
  if t == Cint(Int(C.EXT_TEXT))
    tp = reinterpret(Ptr{C.turso_extension_text_t}, reinterpret(UInt64, v.payload))
    tx = unsafe_load(tp); Libc.free(tx.text); Libc.free(tp)
  elseif t == Cint(Int(C.EXT_BLOB))
    bp = reinterpret(Ptr{C.turso_extension_blob_t}, reinterpret(UInt64, v.payload))
    bl = unsafe_load(bp); Libc.free(bl.data); Libc.free(bp)
  end
  return nothing
end

# Trampoline matching turso_scalar_function_t. Returns turso_value_t BY VALUE.
function scalar_trampoline(context::Csize_t, argc::Int32, argv::Ptr{C.turso_value_t},
                          ::Ptr{Cvoid}, ::Ptr{Cvoid})::C.turso_value_t
  local result
  try
    f = SCALAR_REGISTRY[Int(context)]
    args = ntuple(i -> read_arg(unsafe_load(argv, i)), Int(argc))
    result = f(args...)
  catch
    return C.value_null()       # never unwind into Rust
  end
  return make_ret(result)
end

"""
    register_scalar_function(db, name, f; nargs=-1, deterministic=false) -> name

Register the Julia callable `f` as a SQL scalar function `name` on `db`. `f`
receives the marshalled SQL arguments (Int64 / Float64 / String / Vector{UInt8} /
missing) and its return value is marshalled back (integers, reals, strings, byte
vectors, `nothing`/`missing` → SQL NULL). `nargs=-1` accepts any arity. The
callable is rooted for the connection's lifetime and unregistered on `close`.
"""
function register_scalar_function(db::DB, name::AbstractString, f;
                                  nargs::Integer=-1, deterministic::Bool=false)
  key = next_key()
  SCALAR_REGISTRY[key] = f
  db.scalars[key] = name
  cb = @cfunction(scalar_trampoline, C.turso_value_t,
                  (Csize_t, Int32, Ptr{C.turso_value_t}, Ptr{Cvoid}, Ptr{Cvoid}))
  vd = @cfunction(value_destructor, Cvoid, (Ptr{C.turso_value_t},))
  code, err = C.register_scalar_function(connptr(db), name, Int32(nargs), deterministic,
                                         UInt(key), cb, vd)
  check(code, err)
  return name
end

# Aggregate trampolines: `init` mallocs a turso_agg_ctx_t and registers the
# per-aggregation Julia state in AGG_STATES keyed by that ctx pointer; `step`
# folds; `final` computes, drops the state, and frees the ctx (exactly once).
function agg_init_trampoline(context::Csize_t)::Ptr{C.turso_agg_ctx_t}
  box = Ptr{C.turso_agg_ctx_t}(Libc.malloc(sizeof(C.turso_agg_ctx_t)))
  unsafe_store!(box, C.turso_agg_ctx_t(C_NULL))
  try
    spec = AGG_SPECS[Int(context)]
    st = spec.init()
    AGG_STATES[Ptr{Cvoid}(box)] = (spec, Ref{Any}(st))
  catch
    # Couldn't build state — leave no AGG_STATES entry; step/final treat this
    # aggregation as a no-op and still free the ctx in final.
  end
  return box
end

function agg_step_trampoline(context::Csize_t, ctx::Ptr{C.turso_agg_ctx_t},
                             argc::Int32, argv::Ptr{C.turso_value_t})::C.turso_value_t
  st = get(AGG_STATES, Ptr{Cvoid}(ctx), nothing)
  if st !== nothing
    spec, stref = st
    try
      args = ntuple(i -> read_arg(unsafe_load(argv, i)), Int(argc))
      stref[] = spec.step(stref[], args...)
    catch
    end
  end
  return C.value_null()    # step return is ignored by Turso
end

function agg_final_trampoline(context::Csize_t, ctx::Ptr{C.turso_agg_ctx_t})::C.turso_value_t
  key = Ptr{Cvoid}(ctx)
  st = get(AGG_STATES, key, nothing)
  result = nothing
  if st !== nothing
    spec, stref = st
    try
      result = spec.final(stref[])
    catch
      result = nothing      # never unwind into Rust; NULL on error
    end
    delete!(AGG_STATES, key)
  end
  Libc.free(ctx)
  return make_ret(result)
end

"""
    register_aggregate_function(db, name; init, step, final, nargs=-1) -> name

Register a Julia aggregate as a SQL aggregate function `name` on `db`. `init()`
returns a fresh accumulator state; `step(state, args...)` folds one row's
marshalled SQL arguments into the state and returns the new state; `final(state)`
returns the aggregate result, marshalled back like a scalar return. `nargs=-1`
accepts any arity. The triple is rooted for the connection's lifetime and
unregistered on `close`.
"""
function register_aggregate_function(db::DB, name::AbstractString;
                                     init, step, final, nargs::Integer=-1)
  key = next_key()
  AGG_SPECS[key] = (init=init, step=step, final=final)
  db.aggregates[key] = name
  initcb  = @cfunction(agg_init_trampoline, Ptr{C.turso_agg_ctx_t}, (Csize_t,))
  stepcb  = @cfunction(agg_step_trampoline, C.turso_value_t,
                       (Csize_t, Ptr{C.turso_agg_ctx_t}, Int32, Ptr{C.turso_value_t}))
  finalcb = @cfunction(agg_final_trampoline, C.turso_value_t,
                       (Csize_t, Ptr{C.turso_agg_ctx_t}))
  vd = @cfunction(value_destructor, Cvoid, (Ptr{C.turso_value_t},))
  code, err = C.register_aggregate_function(connptr(db), name, Int32(nargs), UInt(key),
                                            initcb, stepcb, finalcb, vd)
  check(code, err)
  return name
end

function collation_trampoline(context::Csize_t, lptr::Ptr{UInt8}, llen::Csize_t,
                              rptr::Ptr{UInt8}, rlen::Csize_t)::Int32
  try
    cmpf  = COLLATION_REGISTRY[Int(context)]
    left  = unsafe_string(lptr, Int(llen))
    right = unsafe_string(rptr, Int(rlen))
    Int32(sign(cmpf(left, right)))
  catch
    Int32(0)   # never unwind a Julia error across the C boundary
  end
end

"""
    register_collation(db, name, cmp) -> name

Register the Julia callable `cmp(a::String, b::String)::Int` as the SQL collation
`name` on `db` (returns `<0/0/>0`). Unregistered on `close`.
"""
function register_collation(db::DB, name::AbstractString, cmp)
  key = next_key()
  COLLATION_REGISTRY[key] = cmp
  db.collations[key] = name
  cb = @cfunction(collation_trampoline, Int32, (Csize_t, Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t))
  code, err = C.register_collation(connptr(db), name, UInt(key), cb)
  check(code, err)
  return name
end

"Enable or disable native extension loading on `db`."
enable_load_extension(db::DB, enabled::Bool=true) = (check(C.enable_load_extension(connptr(db), enabled)...); nothing)

"Load a native extension from `path`. Throws `TursoException` on failure."
load_extension(db::DB, path::AbstractString) = (check(C.load_extension(connptr(db), path)...); nothing)

# --- Public exports ------------------------------------------------------------

"Semantic version of the linked Turso native library."
turso_version() = C.turso_version()

export DB, TursoException, turso_version, executescript, changes, transaction,
       register_scalar_function, register_aggregate_function, register_collation,
       enable_load_extension, load_extension
