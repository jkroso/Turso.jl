using Test
using Turso
import DBInterface

@testset "metadata + script" begin
  db = DBInterface.connect(Turso.DB, ":memory:")
  Turso.executescript(db, """
      CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT);
      INSERT INTO t (v) VALUES ('a');
      INSERT INTO t (v) VALUES ('b');
  """)
  @test DBInterface.lastrowid(db) == 2
  n = count(_ -> true, DBInterface.execute(db, "SELECT id FROM t"))
  @test n == 2
  close(db)
end

@testset "changes" begin
    db = DBInterface.connect(Turso.DB, ":memory:")
    DBInterface.execute(db, "CREATE TABLE c (x INTEGER)")
    DBInterface.execute(db, "INSERT INTO c VALUES (1),(2),(3)")
    @test Turso.changes(db) == 3
    DBInterface.execute(db, "DELETE FROM c WHERE x > 1")
    @test Turso.changes(db) == 2
    close(db)
end
