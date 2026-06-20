using Test
using Turso
import DBInterface

@testset "execute + typed reads" begin
  db = DBInterface.connect(Turso.DB, ":memory:")
  DBInterface.execute(db, "CREATE TABLE t (i INTEGER, r REAL, s TEXT, b BLOB, n INTEGER)")
  DBInterface.execute(db, "INSERT INTO t VALUES (42, 3.5, 'hi', x'00ff', NULL)")

  rows = collect(DBInterface.execute(db, "SELECT i, r, s, b, n FROM t"))
  @test length(rows) == 1
  row = rows[1]
  @test row.i === Int64(42)
  @test row.r === 3.5
  @test row.s == "hi"
  @test row.b == UInt8[0x00, 0xff]
  @test row.n === missing
  close(db)
end
