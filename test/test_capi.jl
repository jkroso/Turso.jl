using Test
import Turso: C

@testset "C layer: lifecycle" begin
  code, db, err = C.database_new(":memory:")
  @test code == C.TURSO_OK
  @test db != C_NULL
  @test C.take_error(err) === nothing

  code, err = C.database_open(db)
  @test code == C.TURSO_OK

  code, conn, err = C.database_connect(db)
  @test code == C.TURSO_OK
  @test conn != C_NULL

  code, err = C.connection_close(conn)
  @test code == C.TURSO_OK
  C.connection_deinit(conn)
  C.database_deinit(db)
end
