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
