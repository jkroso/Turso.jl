using Test
using Turso
import DBInterface

@testset "custom aggregate" begin
    db = DBInterface.connect(Turso.DB, ":memory:")
    DBInterface.execute(db, "CREATE TABLE t (x INTEGER)")
    DBInterface.execute(db, "INSERT INTO t VALUES (1),(2),(3),(4)")

    Turso.register_aggregate_function(db, "jsum";
        init = () -> Ref(0),
        step = (st, v) -> (st[] += v; st),
        final = st -> st[],
        nargs = 1)

    r = only(collect(DBInterface.execute(db, "SELECT jsum(x) AS s FROM t")))
    @test r.s == 10
    close(db)
end
