using Test
using Turso
import DBInterface

@testset "transactions" begin
  db = DBInterface.connect(Turso.DB, ":memory:")
  DBInterface.execute(db, "CREATE TABLE t (a INTEGER)")

  Turso.transaction(db) do
    DBInterface.execute(db, "INSERT INTO t VALUES (1)")
    DBInterface.execute(db, "INSERT INTO t VALUES (2)")
  end
  @test count(_ -> true, DBInterface.execute(db, "SELECT a FROM t")) == 2

  @test_throws ErrorException Turso.transaction(db) do
    DBInterface.execute(db, "INSERT INTO t VALUES (3)")
    error("boom")               # forces ROLLBACK
  end
  @test count(_ -> true, DBInterface.execute(db, "SELECT a FROM t")) == 2
  close(db)
end
