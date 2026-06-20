DBInterface.lastrowid(db::DB) = C.last_insert_rowid(_conn(db))

function executescript(db::DB, sql::AbstractString)
  conn = _conn(db)
  remaining = String(sql)
  while !isempty(strip(remaining))
    code, stmt, tail, err = C.prepare_first(conn, remaining)
    check(code, err)
    stmt == C_NULL && break
    try
      if tail != 0
        while true
          c, e = C.statement_step(stmt)
          c == C.TURSO_DONE && break
          c == C.TURSO_ROW && continue
          check(c, e)
        end
        db.last_changes = C.statement_n_change(stmt)
      end
    finally
      C.statement_finalize(stmt)
      C.statement_deinit(stmt)
    end
    tail == 0 && break
    remaining = remaining[nextind(remaining, 0, tail + 1):end]
  end
  return db
end

changes(db::DB) = db.last_changes
