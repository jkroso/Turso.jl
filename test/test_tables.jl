using Test
using Turso
import DBInterface, Tables

@testset "Tables.jl" begin
    db = DBInterface.connect(Turso.DB, ":memory:")
    DBInterface.execute(db, "CREATE TABLE t (a INTEGER, b TEXT)")
    DBInterface.execute(db, "INSERT INTO t VALUES (1, 'x'), (2, 'y')")

    ct = Tables.columntable(DBInterface.execute(db, "SELECT a, b FROM t ORDER BY a"))
    @test ct.a == [1, 2]
    @test ct.b == ["x", "y"]

    rt = Tables.rowtable(DBInterface.execute(db, "SELECT a, b FROM t ORDER BY a"))
    @test rt[1] == (a=1, b="x")
    close(db)
end
