### Added

- `QueryBuilder.paginateJson(columns: ...)` returns a JSON page of explicitly selected raw columns. SQLite can write the cells without constructing a map per row (#750).

### Upgrade notes

- `QueryBuilder.paginateJson` and the internal `selectColumns` members on `SqliteDriver`, `ListeningQueryExecutor` and `QueryExceptionExecutor` take precedence over extensions with those names.
