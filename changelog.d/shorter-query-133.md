### Changed

- Database: a query on PostgreSQL or MySQL that finds a free connection costs less CPU. The drivers send it and read its answer with fewer steps in between, and a server no longer makes an event of every query to learn how long it waited for its connection. Errors, traces, listeners, time limits, transactions and the order of the queries are as before.
- Models: `find`, `findOrFail` and a model bound in a route by its key keep their SQL instead of building it each time, unless the query asks for anything more or the model has global scopes. The SQL is the same.

### Added

- `PoolWaitTeller`: a pooled database driver that says itself how long each query waited for its connection. The PostgreSQL and MySQL drivers do. A driver without it works as before; the server then learns the number from an event of every query, which costs more CPU.

### Upgrade notes

- `package:daravel/daravel.dart` and `package:daravel/database.dart` export a new name, `PoolWaitTeller`: hide it in the import if you have a class of that name.
