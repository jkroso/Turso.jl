using Kip
@use Test: @test, @testset, @test_throws
@use DBInterface
@use Tables
@use "../main.jl" => Turso
@use "../main.jl" check
const C = Turso.C
const TursoException = Turso.TursoException

@testset "Turso.jl" begin
  @testset "native library loads" begin
    @test occursin(r"^\d+\.\d+\.\d+", Turso.turso_version())
  end
  for f in ("test_capi.jl", "test_errors.jl", "test_db.jl", "test_query.jl",
            "test_bind.jl", "test_meta.jl", "test_tables.jl", "test_transaction.jl",
            "test_functions.jl", "test_aggregates.jl", "test_collation.jl",
            "test_sync_hooks.jl", "test_sync.jl")
    include(f)
  end
end
