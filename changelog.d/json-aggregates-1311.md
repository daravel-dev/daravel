### Fixed

- `sum('meta->views')` and the other aggregates of a JSON path work on a query with `having` and no `select()`, where the statement failed with an unknown column. PostgreSQL has no sum or average of a JSON path, with or without `having`.
