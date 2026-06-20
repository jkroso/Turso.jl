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
