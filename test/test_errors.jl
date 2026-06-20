using Test
import Turso: C
using Turso: TursoException

@testset "errors" begin
    _, db, _ = C.database_new(":memory:"); C.database_open(db)
    _, conn, _ = C.database_connect(db)
    code, stmt, err = C.prepare_single(conn, "SELECT bogus syntax !!")
    @test code != C.TURSO_OK
    ex = try
        Turso.check(code, err); nothing
    catch e
        e
    end
    @test ex isa TursoException
    @test ex.msg !== nothing && !isempty(ex.msg)
    C.connection_deinit(conn); C.database_deinit(db)
end
