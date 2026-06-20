using Test
using Turso

@testset "Turso.jl" begin
  @testset "native library loads" begin
    v = Turso.turso_version()
    @test v isa String
    @test occursin(r"^\d+\.\d+\.\d+", v)
  end

  include("test_capi.jl")
  include("test_errors.jl")
  include("test_db.jl")
  include("test_query.jl")
  include("test_bind.jl")
  include("test_meta.jl")
  include("test_tables.jl")
  include("test_transaction.jl")
  include("test_functions.jl")
  include("test_aggregates.jl")
  include("test_collation.jl")
end
