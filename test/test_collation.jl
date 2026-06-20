using Test
using Turso
import DBInterface

@testset "collation" begin
  db = DBInterface.connect(Turso.DB, ":memory:")
  # Reverse collation: sorts descending by normal order.
  Turso.register_collation(db, "REV", (a, b) -> cmp(b, a))
  DBInterface.execute(db, "CREATE TABLE t (s TEXT)")
  DBInterface.execute(db, "INSERT INTO t VALUES ('a'),('b'),('c')")
  out = [r.s for r in DBInterface.execute(db, "SELECT s FROM t ORDER BY s COLLATE REV")]
  @test out == ["c", "b", "a"]
  close(db)
end

@testset "extension API present" begin
  db = DBInterface.connect(Turso.DB, ":memory:")
  @test Turso.enable_load_extension(db, true) === nothing
  @test_throws Exception Turso.load_extension(db, "/nonexistent/ext.so")
  close(db)
end
