@use "./db" DB
@use DBInterface

"""
    transaction(f, db) -> f()

Run `f` inside a transaction: `COMMIT` on success (returning `f()`'s value),
`ROLLBACK` and rethrow on error.
"""
function transaction(f, db::DB)
  DBInterface.execute(db, "BEGIN")
  try
    result = f()
    DBInterface.execute(db, "COMMIT")
    return result
  catch
    try
      DBInterface.execute(db, "ROLLBACK")
    catch rollback_err
      @warn "ROLLBACK failed; original error will be rethrown" exception=rollback_err
    end
    rethrow()
  end
end

DBInterface.transaction(f, db::DB) = transaction(f, db)
