@use "../sync.jl" => Sync
@use "../sync_capi.jl" => SC
@use Sockets

# Locate (building if needed) the tursodb CLI binary, using turso_srcdir written
# by deps/build.jl. Returns the path, or nothing if it cannot be built.
function tursodb_path()
  depsfile = joinpath(@__DIR__, "..", "deps", "deps.jl")
  isfile(depsfile) || return nothing
  content = read(depsfile, String)
  m = match(r"turso_srcdir\s*=\s*\"([^\"]+)\"", content)
  m === nothing && return nothing
  srcdir = m.captures[1]
  bin = joinpath(srcdir, "target", "release", Sys.iswindows() ? "tursodb.exe" : "tursodb")
  isfile(bin) && return bin
  try
    run(`cargo build --release --manifest-path $(joinpath(srcdir, "Cargo.toml")) -p turso_cli`)
  catch
    return nothing
  end
  isfile(bin) ? bin : nothing
end

function free_port()
  s = Sockets.listen(Sockets.IPv4(0), 0)
  p = Int(Sockets.getsockname(s)[2])
  close(s)
  p
end

function wait_port(port; tries=150)
  for _ in 1:tries
    try
      s = Sockets.connect("127.0.0.1", port); close(s); return true
    catch
      sleep(0.1)
    end
  end
  false
end

@testset "sync" begin
  @testset "url helpers" begin
    @test Sync.normalize_url("libsql://db.turso.io") == "https://db.turso.io"
    @test Sync.normalize_url("http://localhost:9") == "http://localhost:9"
    @test Sync.joinurl("http://h:1", "v2/pipeline") == "http://h:1/v2/pipeline"
    @test Sync.joinurl("http://h:1/", "/x") == "http://h:1/x"
  end

  @testset "slice + config ABI" begin
    buf = Vector{UInt8}("héllo")
    s = GC.@preserve buf SC.slice_string(SC.turso_slice_ref_t(pointer(buf), Csize_t(length(buf))))
    @test s == "héllo"
    # database_new is network-free; proves the config struct layout is accepted.
    dir = mktempdir(); p = joinpath(dir, "a.db")
    cp_ = Base.cconvert(Cstring, p); cr = Base.cconvert(Cstring, "http://127.0.0.1:1")
    cc = Base.cconvert(Cstring, "t")
    GC.@preserve cp_ cr cc begin
      cv(b) = Base.unsafe_convert(Cstring, b)
      db = C.turso_database_config_t(UInt64(1), cv(cp_), Cstring(C_NULL), Cstring(C_NULL), Cstring(C_NULL), Cstring(C_NULL))
      sy = SC.turso_sync_database_config_t(cv(cp_), cv(cr), cv(cc), Int32(0), true, Int32(0),
             Int32(0), Cstring(C_NULL), Csize_t(0), false, Cstring(C_NULL), Cstring(C_NULL), Csize_t(0), Csize_t(0))
      code, ptr, err = SC.database_new(db, sy)
      @test code == C.TURSO_OK
      ptr == C_NULL || SC.database_deinit(ptr)
    end
  end

  @testset "replication against local sync server" begin
    bin = tursodb_path()
    if bin === nothing
      @info "skipping sync integration test (tursodb unavailable)"
    else
      serverdir = mktempdir()
      port = free_port()
      proc = run(`$bin $(joinpath(serverdir, "server.db")) --sync-server 127.0.0.1:$(port)`, wait=false)
      try
        @test wait_port(port)
        url = "http://127.0.0.1:$(port)"
        clientdir = mktempdir()
        a = Sync.SyncDB(joinpath(clientdir, "a.db"); remote_url=url, bootstrap_if_empty=true)
        dba = DBInterface.connect(a)
        DBInterface.execute(dba, "CREATE TABLE t(x INTEGER)")
        DBInterface.execute(dba, "INSERT INTO t VALUES (42)")
        Sync.push(a)

        b = Sync.SyncDB(joinpath(clientdir, "b.db"); remote_url=url, bootstrap_if_empty=true)
        Sync.pull(b)
        dbb = DBInterface.connect(b)
        rows = collect(DBInterface.execute(dbb, "SELECT x FROM t ORDER BY x"))
        @test rows == [(x=42,)]

        st = Sync.stats(a)
        @test st.network_sent_bytes >= 0

        # Incremental round: exercises SC.apply_changes (Fix 1 regression test).
        DBInterface.execute(dba, "INSERT INTO t VALUES (99)")
        Sync.push(a)
        applied = Sync.pull(b)
        @test applied == true
        rows2 = collect(DBInterface.execute(dbb, "SELECT x FROM t ORDER BY x"))
        @test rows2 == [(x=42,), (x=99,)]

        close(dbb); close(b); close(dba); close(a)
      finally
        kill(proc)
      end
    end
  end
end
