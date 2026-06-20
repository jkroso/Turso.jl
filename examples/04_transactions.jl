# 04 — Transactions: commit on success, roll back on error.
#
#     julia examples/04_transactions.jl

using Kip
@use "../src/Turso.jl" => Turso
@use DBInterface

db = DBInterface.connect(Turso.DB, ":memory:")
DBInterface.execute(db, "CREATE TABLE account (name TEXT, balance INTEGER)")
DBInterface.execute(db, "INSERT INTO account VALUES ('alice', 100), ('bob', 0)")

total(db) = only(collect(DBInterface.execute(db, "SELECT SUM(balance) AS s FROM account"))).s

# A transaction body that succeeds is committed; the block's value is returned.
moved = Turso.transaction(db) do
    DBInterface.execute(db, "UPDATE account SET balance = balance - 30 WHERE name = 'alice'")
    DBInterface.execute(db, "UPDATE account SET balance = balance + 30 WHERE name = 'bob'")
    30
end
println("committed transfer of $moved; total still $(total(db))")

# If the body throws, the whole transaction is rolled back and the error
# propagates to the caller.
try
    Turso.transaction(db) do
        DBInterface.execute(db, "UPDATE account SET balance = balance - 1000 WHERE name = 'alice'")
        error("insufficient funds")   # forces ROLLBACK
    end
catch e
    println("rolled back: ", e)
end

println("\nfinal balances:")
for row in DBInterface.execute(db, "SELECT name, balance FROM account ORDER BY name")
    println("  $(row.name): $(row.balance)")
end

close(db)
