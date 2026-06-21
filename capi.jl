# Raw 1:1 bindings over `turso.h` (crate `turso_sdk_kit`). Opaque handles are
# `Ptr{Cvoid}`. Functions return raw status codes and out-pointers; the
# high-level layer turns non-OK statuses into exceptions. Loaded as the `C`
# module by main.jl (`@use "./capi" => C`).

# Resolve the native library path written by deps/build.jl.
let f = joinpath(@dirname, "deps", "deps.jl")
  isfile(f) || error("Turso native library not built. Run `julia deps/build.jl` first.")
  include(f)   # defines `const libturso`
end

turso_version() = unsafe_string(ccall((:turso_version, libturso), Cstring, ()))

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

Global one-time Turso initialization. Called automatically from the package's
init; do not invoke again from user code.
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

function __init__()
  code, err = setup()
  if code != TURSO_OK
    msg = take_error(err)
    error("turso_setup failed ($code)" * (msg === nothing ? "" : ": $msg"))
  end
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

set_busy_timeout_ms(conn::Ptr{Cvoid}, ms::Integer) =
  ccall((:turso_connection_set_busy_timeout_ms, libturso), Cvoid,
        (Ptr{Cvoid}, Int64), conn, Int64(ms))

function prepare_single(conn::Ptr{Cvoid}, sql::AbstractString)
  csql = Base.cconvert(Cstring, String(sql))
  stmt = Ref{Ptr{Cvoid}}(C_NULL)
  err  = Ref{Ptr{Cchar}}(C_NULL)
  GC.@preserve csql begin
    code = ccall((:turso_connection_prepare_single, libturso), Cint,
                 (Ptr{Cvoid}, Cstring, Ptr{Ptr{Cvoid}}, Ptr{Ptr{Cchar}}),
                 conn, Base.unsafe_convert(Cstring, csql), stmt, err)
  end
  return StatusCode(code), stmt[], err[]
end

function statement_step(stmt::Ptr{Cvoid})
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_statement_step, libturso), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cchar}}), stmt, err)
  return StatusCode(code), err[]
end

# Drive a statement's own local IO when the connection is in async mode
# (synced connections). No-op-equivalent for synchronous connections.
function statement_run_io(stmt::Ptr{Cvoid})
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_statement_run_io, libturso), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cchar}}), stmt, err)
  return StatusCode(code), err[]
end

column_count(stmt::Ptr{Cvoid}) =
  Int(ccall((:turso_statement_column_count, libturso), Int64, (Ptr{Cvoid},), stmt))

# Column name at 0-based index, copied to a Julia String (the C string is freed);
# `nothing` when unavailable.
function column_name(stmt::Ptr{Cvoid}, i0::Integer)
  p = ccall((:turso_statement_column_name, libturso), Ptr{Cchar}, (Ptr{Cvoid}, Csize_t), stmt, Csize_t(i0))
  p == C_NULL && return nothing
  s = unsafe_string(p)
  ccall((:turso_str_deinit, libturso), Cvoid, (Ptr{Cchar},), p)
  return s
end

row_value_kind(stmt::Ptr{Cvoid}, i0::Integer) =
  ValueType(ccall((:turso_statement_row_value_kind, libturso), Cint,
                  (Ptr{Cvoid}, Csize_t), stmt, Csize_t(i0)))

row_value_int(stmt::Ptr{Cvoid}, i0::Integer) =
  ccall((:turso_statement_row_value_int, libturso), Int64,
        (Ptr{Cvoid}, Csize_t), stmt, Csize_t(i0))

row_value_double(stmt::Ptr{Cvoid}, i0::Integer) =
  ccall((:turso_statement_row_value_double, libturso), Float64,
        (Ptr{Cvoid}, Csize_t), stmt, Csize_t(i0))

# Copy BLOB/TEXT bytes out immediately (pointer valid only until next step/reset/finalize).
function row_value_bytes(stmt::Ptr{Cvoid}, i0::Integer)
  n = ccall((:turso_statement_row_value_bytes_count, libturso), Int64,
            (Ptr{Cvoid}, Csize_t), stmt, Csize_t(i0))
  n < 0 && return nothing
  ptr = ccall((:turso_statement_row_value_bytes_ptr, libturso), Ptr{UInt8},
              (Ptr{Cvoid}, Csize_t), stmt, Csize_t(i0))
  ptr == C_NULL && return nothing
  out = Vector{UInt8}(undef, n)
  n > 0 && unsafe_copyto!(pointer(out), ptr, n)
  return out
end

function statement_finalize(stmt::Ptr{Cvoid})
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_statement_finalize, libturso), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cchar}}), stmt, err)
  return StatusCode(code), err[]
end

function statement_reset(stmt::Ptr{Cvoid})
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_statement_reset, libturso), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cchar}}), stmt, err)
  return StatusCode(code), err[]
end

statement_deinit(stmt::Ptr{Cvoid}) =
  ccall((:turso_statement_deinit, libturso), Cvoid, (Ptr{Cvoid},), stmt)

last_insert_rowid(conn::Ptr{Cvoid}) =
  ccall((:turso_connection_last_insert_rowid, libturso), Int64, (Ptr{Cvoid},), conn)

function prepare_first(conn::Ptr{Cvoid}, sql::AbstractString)
  csql = Base.cconvert(Cstring, String(sql))
  stmt = Ref{Ptr{Cvoid}}(C_NULL)
  tail = Ref{Csize_t}(0)
  err  = Ref{Ptr{Cchar}}(C_NULL)
  GC.@preserve csql begin
    code = ccall((:turso_connection_prepare_first, libturso), Cint,
                 (Ptr{Cvoid}, Cstring, Ptr{Ptr{Cvoid}}, Ptr{Csize_t}, Ptr{Ptr{Cchar}}),
                 conn, Base.unsafe_convert(Cstring, csql), stmt, tail, err)
  end
  return StatusCode(code), stmt[], Int(tail[]), err[]
end

statement_n_change(stmt::Ptr{Cvoid}) =
  ccall((:turso_statement_n_change, libturso), Int64, (Ptr{Cvoid},), stmt)

# Parameter binding (1-based positions). These return the raw status code; the
# high-level layer keeps the bound TEXT/BLOB buffers alive via GC.@preserve.
bind_null(stmt::Ptr{Cvoid}, pos::Integer) =
  ccall((:turso_statement_bind_positional_null, libturso), Cint,
        (Ptr{Cvoid}, Csize_t), stmt, Csize_t(pos))

bind_int(stmt::Ptr{Cvoid}, pos::Integer, v::Int64) =
  ccall((:turso_statement_bind_positional_int, libturso), Cint,
        (Ptr{Cvoid}, Csize_t, Int64), stmt, Csize_t(pos), v)

bind_double(stmt::Ptr{Cvoid}, pos::Integer, v::Float64) =
  ccall((:turso_statement_bind_positional_double, libturso), Cint,
        (Ptr{Cvoid}, Csize_t, Float64), stmt, Csize_t(pos), v)

bind_text(stmt::Ptr{Cvoid}, pos::Integer, ptr::Ptr{UInt8}, len::Integer) =
  ccall((:turso_statement_bind_positional_text, libturso), Cint,
        (Ptr{Cvoid}, Csize_t, Ptr{Cchar}, Csize_t), stmt, Csize_t(pos), ptr, Csize_t(len))

bind_blob(stmt::Ptr{Cvoid}, pos::Integer, ptr::Ptr{UInt8}, len::Integer) =
  ccall((:turso_statement_bind_positional_blob, libturso), Cint,
        (Ptr{Cvoid}, Csize_t, Ptr{Cchar}, Csize_t), stmt, Csize_t(pos), ptr, Csize_t(len))

# 1-based position of a named parameter (the name must include its sigil), or -1.
function named_position(stmt::Ptr{Cvoid}, name::AbstractString)
  cname = Base.cconvert(Cstring, String(name))
  GC.@preserve cname ccall((:turso_statement_named_position, libturso), Int64,
    (Ptr{Cvoid}, Cstring), stmt, Base.unsafe_convert(Cstring, cname))
end

# --- Custom function extension value ABI (turso.h) -----------------------------
#
# Extension value types used by custom-function callbacks. DISTINCT from the row
# `ValueType` enum above: these tag the `turso_value_t` passed to/returned from
# a registered scalar/aggregate function.
@enum ExtValueType::Cint begin
  EXT_NULL = 0
  EXT_INTEGER = 1
  EXT_FLOAT = 2
  EXT_TEXT = 3
  EXT_BLOB = 4
  EXT_ERROR = 5
end

struct turso_extension_text_t
  subtype::Cint           # turso_extension_text_subtype_t
  text::Ptr{UInt8}
  len::UInt32
end

struct turso_extension_blob_t
  data::Ptr{UInt8}
  size::UInt64
end

# Exactly 16 bytes: Cint tag at offset 0, 8-byte payload at offset 8 (Julia
# auto-pads Cint(4) + pad(4) + Int64(8)), matching C `{ enum(4) + pad(4) + union(8) }`.
struct turso_value_t
  value_type::Cint
  payload::Int64          # reinterpret per value_type (Int64 / Float64-bits / pointer)
end

value_int(v::Int64)     = turso_value_t(Cint(Int(EXT_INTEGER)), v)
value_float(v::Float64) = turso_value_t(Cint(Int(EXT_FLOAT)), reinterpret(Int64, v))
value_null()            = turso_value_t(Cint(Int(EXT_NULL)), Int64(0))
value_ptr(tag::ExtValueType, p::Ptr) = turso_value_t(Cint(Int(tag)), reinterpret(Int64, reinterpret(UInt64, p)))

# context lives in the Julia registry; context_destructor is C_NULL, value_destructor
# is a real cfunction so Turso can free our heap-allocated TEXT/BLOB results after copying.
function register_scalar_function(conn::Ptr{Cvoid}, name::AbstractString, argc::Int32,
                                  deterministic::Bool, context::UInt,
                                  callback::Ptr{Cvoid}, value_destructor::Ptr{Cvoid})
  cname = Base.cconvert(Cstring, String(name))
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = GC.@preserve cname ccall((:turso_connection_register_scalar_function, libturso), Cint,
      (Ptr{Cvoid}, Cstring, Int32, Bool, Csize_t, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Ptr{Cchar}}),
      conn, Base.unsafe_convert(Cstring, cname), argc, deterministic,
      Csize_t(context), callback, C_NULL, value_destructor, err)
  return StatusCode(code), err[]
end

# Per-aggregation context handed to init/step/final callbacks (turso_agg_ctx_t).
# `state` is unused by us (we key Julia state by the ctx pointer instead), but the
# layout must match the C struct so Turso can pass it back through step/final.
struct turso_agg_ctx_t
  state::Ptr{Cvoid}
end

# init/step/final are real cfunctions; context_destructor and aggregate_destructor
# are C_NULL (per-aggregation Julia state is dropped in the `final` trampoline).
function register_aggregate_function(conn::Ptr{Cvoid}, name::AbstractString, argc::Int32,
                                     context::UInt, init::Ptr{Cvoid}, step::Ptr{Cvoid},
                                     final::Ptr{Cvoid}, value_destructor::Ptr{Cvoid})
  cname = Base.cconvert(Cstring, String(name))
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = GC.@preserve cname ccall((:turso_connection_register_aggregate_function, libturso), Cint,
      (Ptr{Cvoid}, Cstring, Int32, Csize_t, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid},
       Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Ptr{Cchar}}),
      conn, Base.unsafe_convert(Cstring, cname), argc, Csize_t(context),
      init, step, final, C_NULL, C_NULL, value_destructor, err)
  return StatusCode(code), err[]
end

function unregister_function(conn::Ptr{Cvoid}, name::AbstractString)
  cname = Base.cconvert(Cstring, String(name))
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = GC.@preserve cname ccall((:turso_connection_unregister_function, libturso), Cint,
      (Ptr{Cvoid}, Cstring, Ptr{Ptr{Cchar}}),
      conn, Base.unsafe_convert(Cstring, cname), err)
  return StatusCode(code), err[]
end

# turso_collation_function_t: Int32 (uintptr context, uint8* left, size_t left_len,
#                                    uint8* right, size_t right_len)
# register takes (conn, name, context::uintptr, callback, context_destructor, err)
function register_collation(conn::Ptr{Cvoid}, name::AbstractString, context::UInt,
                            callback::Ptr{Cvoid})
  cname = Base.cconvert(Cstring, String(name))
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = GC.@preserve cname ccall((:turso_connection_register_collation, libturso), Cint,
      (Ptr{Cvoid}, Cstring, Csize_t, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Ptr{Cchar}}),
      conn, Base.unsafe_convert(Cstring, cname), Csize_t(context), callback, C_NULL, err)
  return StatusCode(code), err[]
end

function unregister_collation(conn::Ptr{Cvoid}, name::AbstractString)
  cname = Base.cconvert(Cstring, String(name))
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = GC.@preserve cname ccall((:turso_connection_unregister_collation, libturso), Cint,
      (Ptr{Cvoid}, Cstring, Ptr{Ptr{Cchar}}),
      conn, Base.unsafe_convert(Cstring, cname), err)
  return StatusCode(code), err[]
end

function enable_load_extension(conn::Ptr{Cvoid}, enabled::Bool)
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_connection_enable_load_extension, libturso), Cint,
               (Ptr{Cvoid}, Bool, Ptr{Ptr{Cchar}}), conn, enabled, err)
  return StatusCode(code), err[]
end

function load_extension(conn::Ptr{Cvoid}, path::AbstractString)
  cpath = Base.cconvert(Cstring, String(path))
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = GC.@preserve cpath ccall((:turso_connection_load_extension, libturso), Cint,
      (Ptr{Cvoid}, Cstring, Ptr{Ptr{Cchar}}),
      conn, Base.unsafe_convert(Cstring, cpath), err)
  return StatusCode(code), err[]
end
