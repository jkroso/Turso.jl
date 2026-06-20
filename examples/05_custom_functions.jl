# 05 — Extend SQL with Julia: scalar functions, aggregates, and collations.
#
#     julia examples/05_custom_functions.jl

using Kip
@use "../src/Turso.jl" => Turso
@use DBInterface

db = DBInterface.connect(Turso.DB, ":memory:")

# --- Scalar function: called once per row. ---
Turso.register_scalar_function(db, "shout", s -> uppercase(s); nargs = 1)
# (avoid SQL keywords like ADD when naming functions)
Turso.register_scalar_function(db, "addnums", (a, b) -> a + b; nargs = 2, deterministic = true)

r = only(collect(DBInterface.execute(db, "SELECT shout('hi') AS a, addnums(40, 2) AS b")))
println("scalar: shout('hi')=$(repr(r.a))  addnums(40,2)=$(r.b)")

# --- Aggregate function: init → step (per row) → final. ---
# Here: a sum-of-squares aggregate.
Turso.register_aggregate_function(db, "sumsq";
    init  = () -> Ref(0),
    step  = (st, v) -> (st[] += v^2; st),
    final = st -> st[],
    nargs = 1)

DBInterface.execute(db, "CREATE TABLE nums (x INTEGER)")
DBInterface.execute(db, "INSERT INTO nums VALUES (1),(2),(3),(4)")
agg = only(collect(DBInterface.execute(db, "SELECT sumsq(x) AS s FROM nums")))
println("aggregate: sumsq(1,2,3,4)=$(agg.s)")   # 1+4+9+16 = 30

# --- Collation: custom ordering. REV sorts descending. ---
Turso.register_collation(db, "REV", (a, b) -> cmp(b, a))
DBInterface.execute(db, "CREATE TABLE words (w TEXT)")
DBInterface.execute(db, "INSERT INTO words VALUES ('apple'),('cherry'),('banana')")
ordered = [row.w for row in
           DBInterface.execute(db, "SELECT w FROM words ORDER BY w COLLATE REV")]
println("collation REV: ", ordered)            # cherry, banana, apple

close(db)
