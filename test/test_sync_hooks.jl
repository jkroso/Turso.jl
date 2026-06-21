@testset "async hooks are inert for normal DBs" begin
  db = Turso.DB(":memory:")
  @test db.io_pump === nothing
  @test db.owns_db === true
  # step! reduces to a single step on a synchronous connection
  DBInterface.execute(db, "CREATE TABLE t(x)")
  DBInterface.execute(db, "INSERT INTO t VALUES (1),(2)")
  rows = collect(DBInterface.execute(db, "SELECT x FROM t ORDER BY x"))
  @test rows == [(x=1,), (x=2,)]
  close(db)
end
