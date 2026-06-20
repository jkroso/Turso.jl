import DBInterface

mutable struct Stmt
  db::DB
  ptr::Ptr{Cvoid}
  sql::String
  closed::Bool
  binds::Vector{Any}  # retains TEXT/BLOB buffers passed to C
end

function DBInterface.prepare(db::DB, sql::AbstractString)
  code, ptr, err = C.prepare_single(_conn(db), String(sql))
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

function _column_names(s::Stmt)
  n = C.column_count(s.ptr)
  map(0:n-1) do i
    p = ccall((:turso_statement_column_name, libturso), Ptr{Cchar},
              (Ptr{Cvoid}, Csize_t), s.ptr, Csize_t(i))
    if p == C_NULL
      Symbol("col$(i+1)")
    else
      nm = unsafe_string(p)
      ccall((:turso_str_deinit, libturso), Cvoid, (Ptr{Cchar},), p)
      Symbol(nm)
    end
  end
end

function _read_value(s::Stmt, i0::Integer)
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

mutable struct Query
  stmt::Stmt
  names::Vector{Symbol}
  ncol::Int
  status::C.StatusCode  # status of the most recent step (ROW or DONE)
end

function DBInterface.execute(s::Stmt, params=())
  _reset!(s)
  _bind_all!(s, params)
  names = _column_names(s)
  ncol  = C.column_count(s.ptr)
  code, err = C.statement_step(s.ptr)  # eager first step: runs DDL/DML, fetches first row
  (code == C.TURSO_ROW || code == C.TURSO_DONE) || check(code, err)
  Query(s, names, ncol, code)
end

function DBInterface.execute(db::DB, sql::AbstractString, params=())
  DBInterface.execute(DBInterface.prepare(db, sql), params)
end

# advance=false on the first call (use the eager status); true thereafter (step before reading).
function Base.iterate(q::Query, advance::Bool=false)
  if advance
    code, err = C.statement_step(q.stmt.ptr)
    (code == C.TURSO_ROW || code == C.TURSO_DONE) || check(code, err)
    q.status = code
  end
  q.status == C.TURSO_DONE && return nothing
  vals = ntuple(j -> _read_value(q.stmt, j-1), q.ncol)
  (NamedTuple{Tuple(q.names)}(vals), true)
end

Base.IteratorSize(::Type{Query}) = Base.SizeUnknown()
Base.eltype(::Type{Query}) = NamedTuple

# Replaced with real implementations in Task 7.
_reset!(s::Stmt) = nothing
_bind_all!(s::Stmt, params) = (isempty(params) || error("parameter binding lands in Task 7"))
