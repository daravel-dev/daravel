### Changed

- Database: a query on an open connection goes from `DB` or the query builder to the driver without waiting for anything on the way, and the PostgreSQL driver asks its pool and its connection in one step. One small query costs about 40 % fewer instructions in the application. Errors, listeners, time limits and transactions are as before.
