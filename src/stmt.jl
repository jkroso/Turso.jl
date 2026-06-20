@use "./capi" => C
@use "./types" check TursoException
@use "./db" DB connptr
@use DBInterface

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

# --- Parameter binding (positions are 1-based) ---------------------------------

reset!(s::Stmt) = (check(C.statement_reset(s.ptr)...; ok=(C.TURSO_OK, C.TURSO_DONE)); empty!(s.binds); s)

# Lightweight status check for bind ccalls (no error-message out-param).
checkbind(code::Cint) = C.StatusCode(code) == C.TURSO_OK ||
  throw(TursoException(C.StatusCode(code), "bind failed"))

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

function DBInterface.execute(s::Stmt, params=())
  reset!(s)
  bindall!(s, params)
  names = column_names(s)
  ncol  = C.column_count(s.ptr)
  code, err = C.statement_step(s.ptr)  # eager first step: runs DDL/DML, fetches first row
  (code == C.TURSO_ROW || code == C.TURSO_DONE) || check(code, err)
  s.db.last_changes = C.statement_n_change(s.ptr)
  Query(s, names, ncol, code)
end

DBInterface.execute(db::DB, sql::AbstractString, params=()) =
  DBInterface.execute(DBInterface.prepare(db, sql), params)

# advance=false on the first call (use the eager status); true thereafter (step before reading).
function Base.iterate(q::Query, advance::Bool=false)
  if advance
    code, err = C.statement_step(q.stmt.ptr)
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
