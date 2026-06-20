
@testset "DB lifecycle" begin
  db = DBInterface.connect(Turso.DB, ":memory:")
  @test db isa Turso.DB
  @test isopen(db)
  close(db)
  @test !isopen(db)
  close(db)              # double-close is a no-op
  @test !isopen(db)

  mktempdir() do dir
    path = joinpath(dir, "t.db")
    db2 = Turso.DB(path)
    @test isopen(db2)
    close(db2)
  end
end

@testset "DB is a DBInterface.Connection" begin
  db = Turso.DB(":memory:")
  @test db isa DBInterface.Connection
  close(db)
end
