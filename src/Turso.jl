module Turso

include("libturso.jl")

"""
    Turso.turso_version() -> String

Return the semantic version of the linked Turso native library.
"""
function turso_version()
    ptr = ccall((:turso_version, libturso), Cstring, ())
    return unsafe_string(ptr)   # static string, do NOT free
end

end # module
