function transaction(f, db::DB)
  DBInterface.execute(db, "BEGIN")
  try
    result = f()
    DBInterface.execute(db, "COMMIT")
    return result
  catch
    try
      DBInterface.execute(db, "ROLLBACK")
    catch
    end
    rethrow()
  end
end

DBInterface.transaction(f, db::DB) = transaction(f, db)
