# 01 — Quick start: connect, create, insert, query.
#
# Run from the package root:
#     julia examples/01_quickstart.jl

using Kip
@use "../src/Turso.jl" => Turso
@use DBInterface

# An in-memory database (use a file path for persistence, e.g. "data.db").
db = DBInterface.connect(Turso.DB, ":memory:")

DBInterface.execute(db, """
    CREATE TABLE person (id INTEGER PRIMARY KEY, name TEXT, age INTEGER)
""")

# Insert with positional parameters (1-based `?` placeholders).
DBInterface.execute(db, "INSERT INTO person (name, age) VALUES (?, ?)", ("Ada", 36))
DBInterface.execute(db, "INSERT INTO person (name, age) VALUES (?, ?)", ("Alan", 41))

println("last inserted rowid: ", DBInterface.lastrowid(db))

# Iterate results. Each row is a NamedTuple; access columns by name.
println("\npeople:")
for row in DBInterface.execute(db, "SELECT id, name, age FROM person ORDER BY id")
    println("  #$(row.id)  $(row.name) ($(row.age))")
end

# Materialize all rows at once.
rows = collect(DBInterface.execute(db, "SELECT name FROM person WHERE age > ?", (40,)))
println("\nover 40: ", join((r.name for r in rows), ", "))

close(db)
