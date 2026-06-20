function _reset!(s::Stmt)
  code, err = C.statement_reset(s.ptr)
  check(code, err; ok=(C.TURSO_OK, C.TURSO_DONE))
  empty!(s.binds)
  s
end

# Lightweight status check for bind ccalls (no error message out-param).
_ck(code::Cint) = C.StatusCode(code) == C.TURSO_OK ||
  throw(TursoException(C.StatusCode(code), "bind failed"))

# Bind positions are 1-based.
_bind!(s::Stmt, pos::Integer, ::Union{Nothing,Missing}) =
  _ck(ccall((:turso_statement_bind_positional_null, libturso), Cint,
            (Ptr{Cvoid}, Csize_t), s.ptr, Csize_t(pos)))

_bind!(s::Stmt, pos::Integer, v::Bool) = _bind!(s, pos, Int64(v))

_bind!(s::Stmt, pos::Integer, v::Integer) =
  _ck(ccall((:turso_statement_bind_positional_int, libturso), Cint,
            (Ptr{Cvoid}, Csize_t, Int64), s.ptr, Csize_t(pos), Int64(v)))

_bind!(s::Stmt, pos::Integer, v::Real) =
  _ck(ccall((:turso_statement_bind_positional_double, libturso), Cint,
            (Ptr{Cvoid}, Csize_t, Float64), s.ptr, Csize_t(pos), Float64(v)))

function _bind!(s::Stmt, pos::Integer, v::AbstractString)
  buf = Vector{UInt8}(codeunits(String(v)))
  push!(s.binds, buf)
  _ck(GC.@preserve buf ccall((:turso_statement_bind_positional_text, libturso), Cint,
        (Ptr{Cvoid}, Csize_t, Ptr{Cchar}, Csize_t),
        s.ptr, Csize_t(pos), pointer(buf), Csize_t(length(buf))))
end

function _bind!(s::Stmt, pos::Integer, v::AbstractVector{UInt8})
  buf = Vector{UInt8}(v)
  push!(s.binds, buf)
  _ck(GC.@preserve buf ccall((:turso_statement_bind_positional_blob, libturso), Cint,
        (Ptr{Cvoid}, Csize_t, Ptr{Cchar}, Csize_t),
        s.ptr, Csize_t(pos), pointer(buf), Csize_t(length(buf))))
end

_bind!(s::Stmt, pos::Integer, v) =
  throw(ArgumentError("cannot bind $(typeof(v)); convert to Int64/Float64/String/Vector{UInt8}/missing"))

# Try ":name", "@name", "\$name" prefixes; return 1-based position or -1.
function _named_position(s::Stmt, name::AbstractString)
  for pre in (":", "@", "\$")
    cand = Base.cconvert(Cstring, pre * name)
    pos = GC.@preserve cand ccall((:turso_statement_named_position, libturso), Int64,
              (Ptr{Cvoid}, Cstring), s.ptr, Base.unsafe_convert(Cstring, cand))
    pos > 0 && return Int(pos)
  end
  return -1
end

_bind_all!(s::Stmt, ::Tuple{}) = nothing

function _bind_all!(s::Stmt, params::Union{Tuple,AbstractVector})
  for (i, v) in enumerate(params)
    _bind!(s, i, v)
  end
end

function _bind_all!(s::Stmt, params::Union{NamedTuple,AbstractDict})
  for (k, v) in pairs(params)
    name = string(k)
    pos = _named_position(s, name)
    pos > 0 || throw(ArgumentError("no such named parameter: $name"))
    _bind!(s, pos, v)
  end
end
