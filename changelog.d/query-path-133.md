### Changed

- Database: a query on an open connection goes from `DB` or the query builder to the driver without waiting for anything on the way, and the PostgreSQL driver asks its pool and its connection in one step. One small query costs about 40 % fewer instructions in the application. Errors, listeners, time limits and transactions are as before, but for the two upgrade notes.

### Upgrade notes

- A query on an open connection is sent before the call returns. The first `DB.listen` of an application, registered in the same turn after the call, no longer hears that query: register it before.
- A `CancellationToken` cancelled in the same turn, after the call, no longer keeps the query from running: cancel it before, or check the token yourself.
