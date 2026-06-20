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

@testset "C layer: SELECT 1" begin
  _, db, _ = C.database_new(":memory:"); C.database_open(db)
  _, conn, _ = C.database_connect(db)

  code, stmt, err = C.prepare_single(conn, "SELECT 1")
  @test code == C.TURSO_OK
  @test stmt != C_NULL

  code, err = C.statement_step(stmt)
  @test code == C.TURSO_ROW
  @test C.column_count(stmt) == 1
  @test C.row_value_kind(stmt, 0) == C.TURSO_TYPE_INTEGER
  @test C.row_value_int(stmt, 0) == 1

  code, err = C.statement_step(stmt)
  @test code == C.TURSO_DONE

  C.statement_finalize(stmt); C.statement_deinit(stmt)
  C.connection_deinit(conn); C.database_deinit(db)
end
