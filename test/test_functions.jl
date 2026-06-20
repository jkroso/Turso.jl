using Test
using Turso
import DBInterface

@testset "custom scalar function" begin
    # ABI guard: turso_value_t must be exactly 16 bytes or every call corrupts.
    @test sizeof(Turso.C.turso_value_t) == 16

    db = DBInterface.connect(Turso.DB, ":memory:")
    Turso.register_scalar_function(db, "julia_add", (a, b) -> a + b; nargs=2, deterministic=true)
    Turso.register_scalar_function(db, "shout", s -> uppercase(s); nargs=1)

    r = only(collect(DBInterface.execute(db, "SELECT julia_add(40, 2) AS x")))
    @test r.x == 42
    r2 = only(collect(DBInterface.execute(db, "SELECT shout('hi') AS y")))
    @test r2.y == "HI"
    close(db)
end
