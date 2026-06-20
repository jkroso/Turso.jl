"""
Raw 1:1 bindings over `turso.h` (crate `turso_sdk_kit`). Opaque handles are
`Ptr{Cvoid}`. Functions return raw status codes and out-pointers; the
high-level layer turns non-OK statuses into exceptions.
"""
module C

import ..Turso: libturso

@enum StatusCode::Cint begin
  TURSO_OK = 0
  TURSO_DONE = 1
  TURSO_ROW = 2
  TURSO_IO = 3
  TURSO_BUSY = 4
  TURSO_INTERRUPT = 5
  TURSO_BUSY_SNAPSHOT = 6
  TURSO_ERROR = 127
  TURSO_MISUSE = 128
  TURSO_CONSTRAINT = 129
  TURSO_READONLY = 130
  TURSO_DATABASE_FULL = 131
  TURSO_NOTADB = 132
  TURSO_CORRUPT = 133
  TURSO_IOERR = 134
end

@enum ValueType::Cint begin
  TURSO_TYPE_UNKNOWN = 0
  TURSO_TYPE_INTEGER = 1
  TURSO_TYPE_REAL = 2
  TURSO_TYPE_TEXT = 3
  TURSO_TYPE_BLOB = 4
  TURSO_TYPE_NULL = 5
end

struct turso_config_t
  logger::Ptr{Cvoid}
  log_level::Cstring
end

struct turso_database_config_t
  async_io::UInt64
  path::Cstring
  experimental_features::Cstring
  vfs::Cstring
  encryption_cipher::Cstring
  encryption_hexkey::Cstring
end

# Read an out-error pointer (Ptr{Cchar}); copy to a Julia String and free it.
function take_error(errptr::Ptr{Cchar})
  errptr == C_NULL && return nothing
  s = unsafe_string(errptr)
  ccall((:turso_str_deinit, libturso), Cvoid, (Ptr{Cchar},), errptr)
  return s
end

"""
    setup(; log_level=get(ENV, "TURSO_LOG", nothing)) -> (StatusCode, err_ptr)

Global one-time Turso initialization. Called automatically from `Turso.__init__`;
do not invoke again from user code.
"""
function setup(; log_level::Union{Nothing,AbstractString}=get(ENV, "TURSO_LOG", nothing))
  clvl = log_level === nothing ? nothing : Base.cconvert(Cstring, String(log_level))
  lvl  = clvl === nothing ? Cstring(C_NULL) : Base.unsafe_convert(Cstring, clvl)
  err  = Ref{Ptr{Cchar}}(C_NULL)
  GC.@preserve clvl begin
    cfg = turso_config_t(C_NULL, lvl)
    code = ccall((:turso_setup, libturso), Cint,
                 (Ptr{turso_config_t}, Ptr{Ptr{Cchar}}), Ref(cfg), err)
  end
  return StatusCode(code), err[]
end

function database_new(path::AbstractString;
                      vfs::Union{Nothing,AbstractString}=nothing,
                      experimental_features::Union{Nothing,AbstractString}=nothing)
  cpath = Base.cconvert(Cstring, String(path))
  cvfs  = vfs === nothing ? nothing : Base.cconvert(Cstring, String(vfs))
  cexp  = experimental_features === nothing ? nothing : Base.cconvert(Cstring, String(experimental_features))
  db  = Ref{Ptr{Cvoid}}(C_NULL)
  err = Ref{Ptr{Cchar}}(C_NULL)
  GC.@preserve cpath cvfs cexp begin
    cfg = turso_database_config_t(
      0,
      Base.unsafe_convert(Cstring, cpath),
      cexp === nothing ? Cstring(C_NULL) : Base.unsafe_convert(Cstring, cexp),
      cvfs === nothing ? Cstring(C_NULL) : Base.unsafe_convert(Cstring, cvfs),
      Cstring(C_NULL), Cstring(C_NULL))
    code = ccall((:turso_database_new, libturso), Cint,
                 (Ptr{turso_database_config_t}, Ptr{Ptr{Cvoid}}, Ptr{Ptr{Cchar}}),
                 Ref(cfg), db, err)
  end
  return StatusCode(code), db[], err[]
end

function database_open(db::Ptr{Cvoid})
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_database_open, libturso), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cchar}}), db, err)
  return StatusCode(code), err[]
end

function database_connect(db::Ptr{Cvoid})
  conn = Ref{Ptr{Cvoid}}(C_NULL)
  err  = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_database_connect, libturso), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cvoid}}, Ptr{Ptr{Cchar}}), db, conn, err)
  return StatusCode(code), conn[], err[]
end

function connection_close(conn::Ptr{Cvoid})
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_connection_close, libturso), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cchar}}), conn, err)
  return StatusCode(code), err[]
end

database_deinit(db::Ptr{Cvoid}) =
  ccall((:turso_database_deinit, libturso), Cvoid, (Ptr{Cvoid},), db)

connection_deinit(conn::Ptr{Cvoid}) =
  ccall((:turso_connection_deinit, libturso), Cvoid, (Ptr{Cvoid},), conn)

end # module C
