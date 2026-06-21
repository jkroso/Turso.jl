# Raw 1:1 bindings over `sync/sdk-kit/turso_sync.h` (crate `turso_sync_sdk_kit`).
# Loaded as the `SC` module by sync.jl. Opaque handles are `Ptr{Cvoid}`; functions
# return raw status codes + out-pointers, mirroring capi.jl. Reuses the shared
# status enum and `turso_database_config_t` from the base C layer.
@use "./capi" => C

let f = joinpath(@dirname, "deps", "deps.jl")
  isfile(f) || error("Turso native library not built. Run `julia deps/build.jl` first.")
  include(f)   # defines `const libturso`, `const libturso_sync`, `const turso_srcdir`
end

@enum IoRequestType::Cint begin
  TURSO_SYNC_IO_NONE = 0
  TURSO_SYNC_IO_HTTP = 1
  TURSO_SYNC_IO_FULL_READ = 2
  TURSO_SYNC_IO_FULL_WRITE = 3
end

@enum OpResultType::Cint begin
  TURSO_ASYNC_RESULT_NONE = 0
  TURSO_ASYNC_RESULT_CONNECTION = 1
  TURSO_ASYNC_RESULT_CHANGES = 2
  TURSO_ASYNC_RESULT_STATS = 3
end

# { const void* ptr; size_t len } — ownership is never transferred; copy out.
struct turso_slice_ref_t
  ptr::Ptr{Cvoid}
  len::Csize_t
end

function slice_bytes(s::turso_slice_ref_t)
  (s.ptr == C_NULL || s.len == 0) && return UInt8[]
  out = Vector{UInt8}(undef, Int(s.len))
  unsafe_copyto!(pointer(out), Ptr{UInt8}(s.ptr), Int(s.len))
  out
end
slice_string(s::turso_slice_ref_t) = String(slice_bytes(s))

# Read + free a sync error pointer using the SYNC library's allocator.
# (If Task 1 Step 4 found turso_str_deinit is NOT exported by libturso_sync,
#  change `libturso_sync` below to `libturso`.)
function take_error(errptr::Ptr{Cchar})
  errptr == C_NULL && return nothing
  s = unsafe_string(errptr)
  ccall((:turso_str_deinit, libturso_sync), Cvoid, (Ptr{Cchar},), errptr)
  return s
end

# 14 fields, exact order/types from bindgen output of turso_sync.h.
struct turso_sync_database_config_t
  path::Cstring
  remote_url::Cstring
  client_name::Cstring
  long_poll_timeout_ms::Int32
  bootstrap_if_empty::Bool
  reserved_bytes::Int32
  partial_bootstrap_strategy_prefix::Int32
  partial_bootstrap_strategy_query::Cstring
  partial_bootstrap_segment_size::Csize_t
  partial_bootstrap_prefetch::Bool
  remote_encryption_key::Cstring
  remote_encryption_cipher::Cstring
  push_operations_threshold::Csize_t
  pull_bytes_threshold::Csize_t
end

struct turso_sync_io_http_request_t
  url::turso_slice_ref_t
  method::turso_slice_ref_t
  path::turso_slice_ref_t
  body::turso_slice_ref_t
  headers::Int32
end

struct turso_sync_io_http_header_t
  key::turso_slice_ref_t
  value::turso_slice_ref_t
end

struct turso_sync_io_full_read_request_t
  path::turso_slice_ref_t
end

struct turso_sync_io_full_write_request_t
  path::turso_slice_ref_t
  content::turso_slice_ref_t
end

struct turso_sync_stats_t
  cdc_operations::Int64
  main_wal_size::Int64
  revert_wal_size::Int64
  last_pull_unix_time::Int64
  last_push_unix_time::Int64
  network_sent_bytes::Int64
  network_received_bytes::Int64
  revision::turso_slice_ref_t
end

# --- lifecycle ---------------------------------------------------------------
# Caller must GC.@preserve the Cstring buffers inside both configs across this call.
function database_new(db_cfg::C.turso_database_config_t, sync_cfg::turso_sync_database_config_t)
  out = Ref{Ptr{Cvoid}}(C_NULL)
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_sync_database_new, libturso_sync), Cint,
               (Ptr{C.turso_database_config_t}, Ptr{turso_sync_database_config_t},
                Ptr{Ptr{Cvoid}}, Ptr{Ptr{Cchar}}),
               Ref(db_cfg), Ref(sync_cfg), out, err)
  return C.StatusCode(code), out[], err[]
end

# open/create/connect/stats/checkpoint/push_changes/wait_changes share one shape:
# (self) -> (status, op_ptr, err_ptr)
for (jl, sym) in ((:database_open,         :turso_sync_database_open),
                  (:database_create,       :turso_sync_database_create),
                  (:database_connect,      :turso_sync_database_connect),
                  (:database_stats,        :turso_sync_database_stats),
                  (:database_checkpoint,   :turso_sync_database_checkpoint),
                  (:database_push_changes, :turso_sync_database_push_changes),
                  (:database_wait_changes, :turso_sync_database_wait_changes))
  @eval function $jl(self::Ptr{Cvoid})
    op  = Ref{Ptr{Cvoid}}(C_NULL)
    err = Ref{Ptr{Cchar}}(C_NULL)
    code = ccall(($(QuoteNode(sym)), libturso_sync), Cint,
                 (Ptr{Cvoid}, Ptr{Ptr{Cvoid}}, Ptr{Ptr{Cchar}}), self, op, err)
    return C.StatusCode(code), op[], err[]
  end
end

function apply_changes(self::Ptr{Cvoid}, changes::Ptr{Cvoid})
  op  = Ref{Ptr{Cvoid}}(C_NULL)
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_sync_database_apply_changes, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Ptr{Cvoid}}, Ptr{Ptr{Cchar}}),
               self, changes, op, err)
  return C.StatusCode(code), op[], err[]
end

# --- async operation ---------------------------------------------------------
function operation_resume(op::Ptr{Cvoid})
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_sync_operation_resume, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cchar}}), op, err)
  return C.StatusCode(code), err[]
end

operation_result_kind(op::Ptr{Cvoid}) =
  OpResultType(ccall((:turso_sync_operation_result_kind, libturso_sync), Cint, (Ptr{Cvoid},), op))

function operation_result_extract_connection(op::Ptr{Cvoid})
  conn = Ref{Ptr{Cvoid}}(C_NULL)
  code = ccall((:turso_sync_operation_result_extract_connection, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cvoid}}), op, conn)
  return C.StatusCode(code), conn[]
end

function operation_result_extract_changes(op::Ptr{Cvoid})
  ch = Ref{Ptr{Cvoid}}(C_NULL)
  code = ccall((:turso_sync_operation_result_extract_changes, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cvoid}}), op, ch)
  return C.StatusCode(code), ch[]
end

function operation_result_extract_stats(op::Ptr{Cvoid})
  st = Ref{turso_sync_stats_t}()
  code = ccall((:turso_sync_operation_result_extract_stats, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{turso_sync_stats_t}), op, st)
  return C.StatusCode(code), st[]
end

# --- IO queue ----------------------------------------------------------------
function io_take_item(self::Ptr{Cvoid})
  item = Ref{Ptr{Cvoid}}(C_NULL)
  err  = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_sync_database_io_take_item, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cvoid}}, Ptr{Ptr{Cchar}}), self, item, err)
  return C.StatusCode(code), item[], err[]
end

function io_step_callbacks(self::Ptr{Cvoid})
  err = Ref{Ptr{Cchar}}(C_NULL)
  code = ccall((:turso_sync_database_io_step_callbacks, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{Ptr{Cchar}}), self, err)
  return C.StatusCode(code), err[]
end

io_request_kind(item::Ptr{Cvoid}) =
  IoRequestType(ccall((:turso_sync_database_io_request_kind, libturso_sync), Cint, (Ptr{Cvoid},), item))

function io_request_http(item::Ptr{Cvoid})
  req = Ref{turso_sync_io_http_request_t}()
  code = ccall((:turso_sync_database_io_request_http, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{turso_sync_io_http_request_t}), item, req)
  return C.StatusCode(code), req[]
end

function io_request_http_header(item::Ptr{Cvoid}, index::Integer)
  h = Ref{turso_sync_io_http_header_t}()
  code = ccall((:turso_sync_database_io_request_http_header, libturso_sync), Cint,
               (Ptr{Cvoid}, Csize_t, Ptr{turso_sync_io_http_header_t}), item, Csize_t(index), h)
  return C.StatusCode(code), h[]
end

function io_request_full_read(item::Ptr{Cvoid})
  r = Ref{turso_sync_io_full_read_request_t}()
  code = ccall((:turso_sync_database_io_request_full_read, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{turso_sync_io_full_read_request_t}), item, r)
  return C.StatusCode(code), r[]
end

function io_request_full_write(item::Ptr{Cvoid})
  r = Ref{turso_sync_io_full_write_request_t}()
  code = ccall((:turso_sync_database_io_request_full_write, libturso_sync), Cint,
               (Ptr{Cvoid}, Ptr{turso_sync_io_full_write_request_t}), item, r)
  return C.StatusCode(code), r[]
end

function io_poison(item::Ptr{Cvoid}, msg::AbstractString)
  buf = Vector{UInt8}(codeunits(String(msg)))
  code = GC.@preserve buf begin
    ref = Ref(turso_slice_ref_t(isempty(buf) ? C_NULL : pointer(buf), Csize_t(length(buf))))
    ccall((:turso_sync_database_io_poison, libturso_sync), Cint,
          (Ptr{Cvoid}, Ptr{turso_slice_ref_t}), item, ref)
  end
  C.StatusCode(code)
end

io_status(item::Ptr{Cvoid}, status::Integer) =
  C.StatusCode(ccall((:turso_sync_database_io_status, libturso_sync), Cint,
                     (Ptr{Cvoid}, Int32), item, Int32(status)))

function io_push_buffer(item::Ptr{Cvoid}, buf::AbstractVector{UInt8})
  data = buf isa Vector{UInt8} ? buf : Vector{UInt8}(buf)
  code = GC.@preserve data begin
    ref = Ref(turso_slice_ref_t(isempty(data) ? C_NULL : pointer(data), Csize_t(length(data))))
    ccall((:turso_sync_database_io_push_buffer, libturso_sync), Cint,
          (Ptr{Cvoid}, Ptr{turso_slice_ref_t}), item, ref)
  end
  C.StatusCode(code)
end

io_done(item::Ptr{Cvoid}) =
  C.StatusCode(ccall((:turso_sync_database_io_done, libturso_sync), Cint, (Ptr{Cvoid},), item))

# --- deinit ------------------------------------------------------------------
database_deinit(self::Ptr{Cvoid})  = ccall((:turso_sync_database_deinit, libturso_sync), Cvoid, (Ptr{Cvoid},), self)
operation_deinit(op::Ptr{Cvoid})   = ccall((:turso_sync_operation_deinit, libturso_sync), Cvoid, (Ptr{Cvoid},), op)
io_item_deinit(item::Ptr{Cvoid})   = ccall((:turso_sync_database_io_item_deinit, libturso_sync), Cvoid, (Ptr{Cvoid},), item)
changes_deinit(ch::Ptr{Cvoid})     = ccall((:turso_sync_changes_deinit, libturso_sync), Cvoid, (Ptr{Cvoid},), ch)
