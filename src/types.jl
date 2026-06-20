@use "./capi" => C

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

# Roots Julia callables registered as SQL scalar/aggregate functions so they
# survive GC for as long as a connection references them. Defined here so
# `Base.close` in db.jl can clean up. Keyed by a monotonically increasing integer
# passed to the C side as `context`.
const SCALAR_REGISTRY = Dict{Int,Any}()
const REG_COUNTER = Ref{Int}(0)
next_key() = (REG_COUNTER[] += 1; REG_COUNTER[])

# Aggregate registries. `AGG_SPECS` roots each registration's init/step/final
# callables keyed by the integer `context`; `AGG_STATES` holds the per-aggregation
# Julia state keyed by the `turso_agg_ctx_t*` pointer (created in init, freed in
# final).
const AGG_SPECS = Dict{Int,NamedTuple{(:init,:step,:final),Tuple{Any,Any,Any}}}()
# Entries are removed only by the aggregate `final` trampoline; an aggregation
# aborted before `final` (query error/interrupt) leaks its entry and its
# malloc'd ctx — `close` does NOT reclaim `AGG_STATES`. Known v0.1.0 limitation.
const AGG_STATES = Dict{Ptr{Cvoid},Any}()

# Collation registry: keys are the integer context passed to C; values are the
# Julia comparison callables.
const COLLATION_REGISTRY = Dict{Int,Any}()
