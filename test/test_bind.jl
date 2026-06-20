using Test
using Turso
import DBInterface

@testset "parameter binding" begin
  db = DBInterface.connect(Turso.DB, ":memory:")
  DBInterface.execute(db, "CREATE TABLE t (a INTEGER, b TEXT, c BLOB)")

  # positional
  DBInterface.execute(db, "INSERT INTO t VALUES (?, ?, ?)", (1, "x", UInt8[0x01,0x02]))
  # named
  DBInterface.execute(db, "INSERT INTO t VALUES (:a, :b, :c)",
                      (a=2, b="y", c=UInt8[0x03]))
  # null + bool (true -> 1 integer)
  DBInterface.execute(db, "INSERT INTO t VALUES (?, ?, ?)", (true, missing, nothing))

  # ORDER BY rowid to get insertion order
  rows = collect(DBInterface.execute(db, "SELECT a, b, c FROM t ORDER BY rowid"))
  @test [r.a for r in rows] == Any[1, 2, 1]   # true binds as 1
  @test rows[1].b == "x"
  @test rows[2].c == UInt8[0x03]
  @test rows[3].b === missing && rows[3].c === missing

  # reuse via prepared statement — query for the unique row (a=2)
  st = DBInterface.prepare(db, "SELECT a FROM t WHERE a = ?")
  @test only(collect(DBInterface.execute(st, (2,)))).a == 2
  # reset and re-execute with different param — both rows with a=1
  @test length(collect(DBInterface.execute(st, (1,)))) == 2
  close(db)
end

@testset "prepared TEXT/BLOB reuse" begin
  db = DBInterface.connect(Turso.DB, ":memory:")
  DBInterface.execute(db, "CREATE TABLE r (s TEXT, b BLOB)")
  st = DBInterface.prepare(db, "INSERT INTO r VALUES (?, ?)")
  DBInterface.execute(st, ("alpha", UInt8[0x01,0x02]))
  DBInterface.execute(st, ("beta",  UInt8[0x03,0x04,0x05]))
  rows = collect(DBInterface.execute(db, "SELECT s, b FROM r ORDER BY rowid"))
  @test rows[1].s == "alpha" && rows[1].b == UInt8[0x01,0x02]
  @test rows[2].s == "beta"  && rows[2].b == UInt8[0x03,0x04,0x05]
  close(db)
end
