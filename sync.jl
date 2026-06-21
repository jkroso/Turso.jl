# Turso.jl sync — high-level driver for Turso Cloud bidirectional replication.
# A separate @use-able module so the base package stays free of any HTTP/sync
# dependency. Implements the caller-driven async IO model of turso_sync.h:
# operations return async handles driven via `drive!`; on TURSO_IO the caller
# executes the queued HTTP/file IO and feeds results back.
#
#   @use "github.com/jkroso/Turso.jl/sync" SyncDB pull push stats checkpoint
#   @use DBInterface: connect, execute
@use "./main" => Turso
@use "./sync_capi" => SC
@use DBInterface
@use "github.com/jkroso/HTTP.jl/client" Request Response write_body connect parseURI
@use "github.com/jkroso/Prospects.jl" assoc
@use "github.com/jkroso/HTTP.jl/Header.jl" Header

const C = Turso.C

# Like Turso.check, but frees sync error strings with the SYNC library's
# allocator (each cdylib statically links its own Rust allocator).
synccheck(code::C.StatusCode, err::Ptr{Cchar}; ok=(C.TURSO_OK,)) =
  code in ok ? code : throw(Turso.TursoException(code, SC.take_error(err)))

# libsql:// is an alias for an https endpoint.
normalize_url(u::AbstractString) =
  startswith(u, "libsql://") ? "https://" * u[length("libsql://")+1:end] : String(u)

joinurl(base::AbstractString, path::AbstractString) =
  rstrip(base, '/') * (startswith(path, "/") ? path : "/" * path)

# --- SyncDB ------------------------------------------------------------------

mutable struct SyncDB
  ptr::Ptr{Cvoid}
  base_url::String
  auth_token::Union{Nothing,String}
  namespace::Union{Nothing,String}
  path::String
  busy_timeout::Union{Nothing,Int}
  @atomic closed::Bool
  conns::Vector{Any}
end

"""
    SyncDB(path; remote_url, auth_token=nothing, namespace=nothing, …) -> SyncDB

Create and open (or bootstrap-create) a synced database at `path` against
`remote_url` (a `libsql://`, `https://`, or `http://` endpoint). `auth_token`, if
given, is sent as `Authorization: Bearer <token>` on every request.
"""
function SyncDB(path::AbstractString; remote_url::AbstractString,
                auth_token=nothing, namespace=nothing,
                client_name::AbstractString="turso-sync-julia",
                bootstrap_if_empty::Bool=true, long_poll_timeout_ms::Integer=0,
                busy_timeout=nothing, experimental_features=nothing,
                partial_bootstrap_prefix::Integer=0, partial_bootstrap_query=nothing,
                partial_bootstrap_segment_size::Integer=0, partial_bootstrap_prefetch::Bool=false,
                remote_encryption_key=nothing, remote_encryption_cipher=nothing,
                push_operations_threshold::Integer=0, pull_bytes_threshold::Integer=0)
  base = normalize_url(String(remote_url))
  cpath   = Base.cconvert(Cstring, String(path))
  cremote = Base.cconvert(Cstring, base)
  cclient = Base.cconvert(Cstring, String(client_name))
  cexp    = experimental_features === nothing ? nothing : Base.cconvert(Cstring, String(experimental_features))
  cquery  = partial_bootstrap_query === nothing ? nothing : Base.cconvert(Cstring, String(partial_bootstrap_query))
  ckey    = remote_encryption_key === nothing ? nothing : Base.cconvert(Cstring, String(remote_encryption_key))
  ccipher = remote_encryption_cipher === nothing ? nothing : Base.cconvert(Cstring, String(remote_encryption_cipher))
  code = C.TURSO_ERROR; ptr = Ptr{Cvoid}(C_NULL); err = Ptr{Cchar}(C_NULL)
  GC.@preserve cpath cremote cclient cexp cquery ckey ccipher begin
    cv(b) = b === nothing ? Cstring(C_NULL) : Base.unsafe_convert(Cstring, b)
    db_cfg = C.turso_database_config_t(UInt64(1), cv(cpath), cv(cexp),
                                       Cstring(C_NULL), Cstring(C_NULL), Cstring(C_NULL))
    sync_cfg = SC.turso_sync_database_config_t(
      cv(cpath), cv(cremote), cv(cclient),
      Int32(long_poll_timeout_ms), Bool(bootstrap_if_empty), Int32(0),
      Int32(partial_bootstrap_prefix), cv(cquery), Csize_t(partial_bootstrap_segment_size),
      Bool(partial_bootstrap_prefetch), cv(ckey), cv(ccipher),
      Csize_t(push_operations_threshold), Csize_t(pull_bytes_threshold))
    code, ptr, err = SC.database_new(db_cfg, sync_cfg)
  end
  synccheck(code, err)
  sdb = SyncDB(ptr, rstrip(base, '/'),
               auth_token === nothing ? nothing : String(auth_token),
               namespace === nothing ? nothing : String(namespace),
               String(path), busy_timeout === nothing ? nothing : Int(busy_timeout),
               false, Any[])
  finalizer(close, sdb)
  # open-or-create with bootstrap.
  c, op, e = SC.database_create(ptr)
  synccheck(c, e)
  try
    drive!(sdb, op)
  finally
    SC.operation_deinit(op)
  end
  sdb
end

Base.isopen(sdb::SyncDB) = !(@atomic sdb.closed)
liveptr(sdb::SyncDB) = (@atomic sdb.closed) ? throw(ArgumentError("SyncDB is closed")) : sdb.ptr

function Base.close(sdb::SyncDB)
  (@atomicswap sdb.closed = true) && return sdb
  for db in sdb.conns
    try close(db) catch end
  end
  empty!(sdb.conns)
  sdb.ptr == C_NULL || SC.database_deinit(sdb.ptr)
  sdb.ptr = C_NULL
  sdb
end
DBInterface.close!(sdb::SyncDB) = close(sdb)

# --- async op driver ---------------------------------------------------------

# Resume `op` to completion, serving the sync IO queue on TURSO_IO; return the
# final result kind. The caller owns `op` and must deinit it afterwards.
function drive!(sdb::SyncDB, op::Ptr{Cvoid})
  while true
    code, err = SC.operation_resume(op)
    synccheck(code, err; ok=(C.TURSO_OK, C.TURSO_IO, C.TURSO_DONE))
    code == C.TURSO_DONE && return SC.operation_result_kind(op)
    code == C.TURSO_IO && process_io_queue!(sdb)
  end
end

# Drain the IO queue, execute each item, then run engine callbacks.
function process_io_queue!(sdb::SyncDB)
  while true
    code, item, err = SC.io_take_item(sdb.ptr)
    synccheck(code, err)
    item == C_NULL && break
    try
      handle_io_item(sdb, item)
    finally
      SC.io_item_deinit(item)
    end
  end
  synccheck(SC.io_step_callbacks(sdb.ptr)...)
end

function handle_io_item(sdb::SyncDB, item::Ptr{Cvoid})
  kind = SC.io_request_kind(item)
  if kind == SC.TURSO_SYNC_IO_HTTP
    http_io(sdb, item)
  elseif kind == SC.TURSO_SYNC_IO_FULL_READ
    full_read_io(item)
  elseif kind == SC.TURSO_SYNC_IO_FULL_WRITE
    full_write_io(item)
  else
    SC.io_done(item)
  end
end

# --- IO handlers (never throw across the C boundary) -------------------------

function http_io(sdb::SyncDB, item::Ptr{Cvoid})
  sock = nothing
  try
    _, req = SC.io_request_http(item)
    method = SC.slice_string(req.method)
    reqpath = SC.slice_string(req.path)
    body = SC.slice_bytes(req.body)
    hdr = Header()
    for i in 0:(req.headers - 1)
      _, h = SC.io_request_http_header(item, i)
      k = SC.slice_string(h.key)
      isempty(k) || (hdr[k] = SC.slice_string(h.value))
    end
    sdb.auth_token === nothing || (hdr["authorization"] = "Bearer " * sdb.auth_token)
    uri = parseURI(joinurl(sdb.base_url, reqpath))
    sdb.namespace === nothing || (uri = assoc(uri, :host, sdb.namespace * "." * uri.host))
    sock = connect(uri)
    r = Request{Symbol(uppercase(method))}(uri=uri, sock=sock, meta=hdr)
    res = write_body(r, body)
    SC.io_status(item, Int(res.status))
    data = read(res)
    isempty(data) || SC.io_push_buffer(item, data)
  catch e
    SC.io_poison(item, sprint(showerror, e))
  finally
    sock === nothing || (isopen(sock) && close(sock))
    SC.io_done(item)
  end
end

function full_read_io(item::Ptr{Cvoid})
  try
    _, r = SC.io_request_full_read(item)
    path = SC.slice_string(r.path)
    if isfile(path)            # missing file ⇒ engine treats as empty
      data = read(path)
      isempty(data) || SC.io_push_buffer(item, data)
    end
  catch e
    SC.io_poison(item, sprint(showerror, e))
  finally
    SC.io_done(item)
  end
end

function full_write_io(item::Ptr{Cvoid})
  try
    _, r = SC.io_request_full_write(item)
    path = SC.slice_string(r.path)
    content = SC.slice_bytes(r.content)
    dir = dirname(path)
    (isempty(dir) || isdir(dir)) || mkpath(dir)
    tmp = path * ".tmp"
    write(tmp, content)
    mv(tmp, path; force=true)
  catch e
    SC.io_poison(item, sprint(showerror, e))
  finally
    SC.io_done(item)
  end
end

# --- public operations -------------------------------------------------------

"Open a local connection to the synced database (a regular `Turso.DB`)."
function DBInterface.connect(sdb::SyncDB)
  code, op, err = SC.database_connect(liveptr(sdb))
  synccheck(code, err)
  conn = Ptr{Cvoid}(C_NULL)
  try
    kind = drive!(sdb, op)
    kind == SC.TURSO_ASYNC_RESULT_CONNECTION ||
      throw(ArgumentError("expected CONNECTION result, got $kind"))
    c, conn = SC.operation_result_extract_connection(op)
    Turso.check(c, Ptr{Cchar}(C_NULL))
  finally
    SC.operation_deinit(op)
  end
  # Known limitation: closing this connection does not pump the sync IO queue,
  # so IO the engine may enqueue during teardown is dropped (acceptable for v1).
  db = Turso.DB(conn, sdb.path, () -> process_io_queue!(sdb); busy_timeout=sdb.busy_timeout)
  push!(sdb.conns, db)
  db
end

"""
    pull(sdb) -> Bool

Wait for remote changes and apply them locally (rebasing local changes on top).
Returns `true` if changes were applied, `false` if none were available.
"""
function pull(sdb::SyncDB)
  code, waitop, err = SC.database_wait_changes(liveptr(sdb))
  synccheck(code, err)
  changes = Ptr{Cvoid}(C_NULL)
  try
    kind = drive!(sdb, waitop)
    kind == SC.TURSO_ASYNC_RESULT_CHANGES ||
      throw(ArgumentError("expected CHANGES result, got $kind"))
    c, changes = SC.operation_result_extract_changes(waitop)
    Turso.check(c, Ptr{Cchar}(C_NULL))
  finally
    SC.operation_deinit(waitop)
  end
  changes == C_NULL && return false
  # apply_changes consumes `changes` (even on error) — never deinit it here.
  code, applyop, err = SC.apply_changes(liveptr(sdb), changes)
  synccheck(code, err)
  try
    drive!(sdb, applyop)
  finally
    SC.operation_deinit(applyop)
  end
  true
end

"Push local changes to the remote (does not fetch remote changes)."
function push(sdb::SyncDB)
  code, op, err = SC.database_push_changes(liveptr(sdb))
  synccheck(code, err)
  try
    drive!(sdb, op)
  finally
    SC.operation_deinit(op)
  end
  sdb
end

"Checkpoint the synced database's local WAL."
function checkpoint(sdb::SyncDB)
  code, op, err = SC.database_checkpoint(liveptr(sdb))
  synccheck(code, err)
  try
    drive!(sdb, op)
  finally
    SC.operation_deinit(op)
  end
  sdb
end

"Collect sync statistics as a `NamedTuple`."
function stats(sdb::SyncDB)
  code, op, err = SC.database_stats(liveptr(sdb))
  synccheck(code, err)
  try
    kind = drive!(sdb, op)
    kind == SC.TURSO_ASYNC_RESULT_STATS ||
      throw(ArgumentError("expected STATS result, got $kind"))
    c, st = SC.operation_result_extract_stats(op)
    Turso.check(c, Ptr{Cchar}(C_NULL))
    return (cdc_operations = st.cdc_operations,
            main_wal_size = st.main_wal_size,
            revert_wal_size = st.revert_wal_size,
            last_pull_unix_time = st.last_pull_unix_time,
            last_push_unix_time = st.last_push_unix_time,
            network_sent_bytes = st.network_sent_bytes,
            network_received_bytes = st.network_received_bytes,
            revision = SC.slice_string(st.revision))   # copied before deinit
  finally
    SC.operation_deinit(op)
  end
end

export SyncDB, pull, push, stats, checkpoint
