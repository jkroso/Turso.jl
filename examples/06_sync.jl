# Sync: replicate a local database against a Turso Cloud remote.
#
# Requires the sync native library: run `julia deps/build.jl` first. Set the
# remote via env vars, e.g.:
#   TURSO_SYNC_URL=libsql://<db>.turso.io TURSO_SYNC_TOKEN=<token> julia examples/06_sync.jl
using Kip
@use "github.com/jkroso/Turso.jl/sync" SyncDB pull push stats checkpoint
@use DBInterface: connect, execute

url = get(ENV, "TURSO_SYNC_URL", "")
isempty(url) && error("set TURSO_SYNC_URL (and TURSO_SYNC_TOKEN) to run this example")

sdb = SyncDB("local.db"; remote_url=url, auth_token=get(ENV, "TURSO_SYNC_TOKEN", nothing))
try
  db = connect(sdb)
  execute(db, "CREATE TABLE IF NOT EXISTS notes(id INTEGER PRIMARY KEY, body TEXT)")
  execute(db, "INSERT INTO notes(body) VALUES (?)", ("hello from Julia",))
  push(sdb)                       # send local changes to the remote
  applied = pull(sdb)             # fetch + apply any remote changes
  @info "pulled remote changes" applied
  for row in execute(db, "SELECT id, body FROM notes ORDER BY id")
    println(row.id, ": ", row.body)
  end
  @info "sync stats" stats(sdb)
  close(db)
finally
  close(sdb)
end
