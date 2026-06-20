import Tables

Tables.istable(::Type{Query}) = true
Tables.rowaccess(::Type{Query}) = true
Tables.rows(q::Query) = q
Tables.schema(::Query) = nothing  # types unknown ahead of time → sinks infer from rows
