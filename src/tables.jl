import Tables

Tables.istable(::Type{Query}) = true
Tables.rowaccess(::Type{Query}) = true
Tables.rows(q::Query) = q
Tables.schema(q::Query) = Tables.Schema(q.names, ntuple(_ -> Union{Missing, Any}, q.ncol))
