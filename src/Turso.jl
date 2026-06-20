module Turso

include("libturso.jl")
include("capi.jl")
include("types.jl")
include("db.jl")
include("stmt.jl")
include("bind.jl")
include("meta.jl")
include("tables.jl")
include("transaction.jl")
include("functions.jl")

"""
    Turso.turso_version() -> String

Return the semantic version of the linked Turso native library.
"""
turso_version() = unsafe_string(ccall((:turso_version, libturso), Cstring, ()))

export TursoException, DB, executescript, changes, transaction, register_scalar_function,
       register_aggregate_function, register_collation, enable_load_extension, load_extension

function __init__()
  code, err = C.setup()
  if code != C.TURSO_OK
    msg = C.take_error(err)
    error("turso_setup failed ($(code))" * (msg === nothing ? "" : ": $msg"))
  end
end

end # module
