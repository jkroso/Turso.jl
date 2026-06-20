# 03 — Tables.jl integration. Query results are a Tables.jl source, so they
# flow into any Tables sink (columntable, rowtable, DataFrame, CSV, …).
#
#     julia examples/03_tables_integration.jl

using Kip
@use "../src/Turso.jl" => Turso
@use DBInterface
@use Tables

db = DBInterface.connect(Turso.DB, ":memory:")
DBInterface.execute(db, "CREATE TABLE sales (item TEXT, qty INTEGER, price REAL)")
DBInterface.execute(db, "INSERT INTO sales VALUES (?, ?, ?)", ("apple",  10, 0.50))
DBInterface.execute(db, "INSERT INTO sales VALUES (?, ?, ?)", ("banana", 6,  0.25))
DBInterface.execute(db, "INSERT INTO sales VALUES (?, ?, ?)", ("cherry", 20, 0.10))

# Column-oriented: a NamedTuple of vectors. Element types are inferred per
# column (here Vector{String}, Vector{Int64}, Vector{Float64}).
ct = Tables.columntable(DBInterface.execute(db, "SELECT item, qty, price FROM sales"))
println("columntable:")
println("  items:  ", ct.item)
println("  qty:    ", ct.qty, "  (", eltype(ct.qty), ")")
println("  revenue: ", sum(ct.qty .* ct.price))

# Row-oriented: a Vector of NamedTuples.
rt = Tables.rowtable(DBInterface.execute(db, "SELECT item, qty FROM sales ORDER BY qty DESC"))
println("\nrowtable (by qty desc):")
foreach(r -> println("  ", r.item, " => ", r.qty), rt)

# If DataFrames is installed, `DataFrame(DBInterface.execute(db, sql))` works too.

close(db)
