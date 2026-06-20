@use "./capi" => C
@use "./types" check SCALAR_REGISTRY AGG_SPECS COLLATION_REGISTRY
@use DBInterface

# A DB wraps one Turso connection which must NOT be used concurrently from
# multiple threads/tasks — serialize access yourself (this mirrors Turso's C
# contract and SQLite.jl).
mutable struct DB
  db::Ptr{Cvoid}
  conn::Ptr{Cvoid}
  @atomic closed::Bool
  path::String
  scalars::Dict{Int,Any}
  aggregates::Dict{Int,Any}
  collations::Dict{Int,Any}
  last_changes::Int64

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
            Dict{Int,Any}(), Dict{Int,Any}(), Dict{Int,Any}(), 0)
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
  C.database_deinit(d.db)
  d.conn = C_NULL
  d.db = C_NULL
  d
end

# The live connection pointer (throws if the DB is closed).
connptr(d::DB) = (@atomic d.closed) ? throw(ArgumentError("DB is closed")) : d.conn

DBInterface.connect(::Type{DB}, path::AbstractString=":memory:"; kw...) = DB(path; kw...)
DBInterface.close!(d::DB) = close(d)
