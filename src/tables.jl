@use "./stmt" Query
@use Tables

Tables.istable(::Type{Query}) = true
Tables.rowaccess(::Type{Query}) = true
Tables.rows(q::Query) = q
Tables.schema(::Query) = nothing   # dynamic typing → let sinks infer column types from the rows
