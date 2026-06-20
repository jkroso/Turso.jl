# 02 — Parameter binding and value types.
#
#     julia examples/02_parameters_and_types.jl

using Kip
@use "../src/Turso.jl" => Turso
@use DBInterface

db = DBInterface.connect(Turso.DB, ":memory:")
DBInterface.execute(db, """
    CREATE TABLE t (i INTEGER, r REAL, s TEXT, b BLOB, n INTEGER)
""")

# Positional params from a Tuple or Vector.
DBInterface.execute(db, "INSERT INTO t VALUES (?, ?, ?, ?, ?)",
                    (42, 3.5, "hi", UInt8[0x00, 0xff], missing))

# Named params from a NamedTuple (or a Dict). Placeholders use :name.
DBInterface.execute(db, "INSERT INTO t VALUES (:i, :r, :s, :b, :n)",
                    (i = 7, r = 2.0, s = "yo", b = UInt8[0x01], n = nothing))

# Booleans bind as 0/1; `missing`/`nothing` bind as SQL NULL.
DBInterface.execute(db, "INSERT INTO t VALUES (?, ?, ?, ?, ?)",
                    (true, 1.0, "on", UInt8[], 99))

# Read the values back — types map: INTEGER→Int64, REAL→Float64,
# TEXT→String, BLOB→Vector{UInt8}, NULL→missing.
println("rows:")
for row in DBInterface.execute(db, "SELECT i, r, s, b, n FROM t ORDER BY rowid")
    println("  i=$(row.i)::$(typeof(row.i))  r=$(row.r)  s=$(repr(row.s))  ",
            "b=$(row.b)  n=$(repr(row.n))")
end

# A prepared statement can be reused with different parameters.
stmt = DBInterface.prepare(db, "SELECT s FROM t WHERE i = ?")
for i in (42, 7)
    hit = only(collect(DBInterface.execute(stmt, (i,))))
    println("i=$i -> s=$(repr(hit.s))")
end

close(db)
