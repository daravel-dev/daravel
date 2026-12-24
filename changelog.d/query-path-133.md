### Added

- `PoolWaitTeller`: a pooled database driver that says itself how long each query waited for its connection. The PostgreSQL and MySQL drivers do. A driver without it works as before; the server then learns the number from an event of every query, which costs more CPU.

### Changed

- Database: a query on an open connection goes from `DB` or the query builder to the driver without waiting for anything on the way, and the PostgreSQL driver asks its pool and its connection in one step. A server no longer makes an event of every query to learn how long it waited for its connection. One small query on PostgreSQL costs about 40 % fewer instructions in the application. Errors, listeners, time limits and transactions are as before, but for the two upgrade notes.
- Models: `find`, `findOrFail` and a model bound in a route by its key keep their SQL instead of building it each time, unless the query asks for anything more or the model has global scopes. The SQL is the same.

### Upgrade notes

- A query on an open connection is sent before the call returns. The first `DB.listen` of an application, registered in the same turn after the call, no longer hears that query: register it before.
- A `CancellationToken` cancelled in the same turn, after the call, no longer keeps the query from running: cancel it before, or check the token yourself.
- `package:daravel/daravel.dart` and `package:daravel/database.dart` export a new name, `PoolWaitTeller`: hide it in the import if you have a class of that name.
