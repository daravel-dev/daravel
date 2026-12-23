### Added

- `UnknownCommitException`: a connection to PostgreSQL, MySQL or MariaDB that is lost after `COMMIT` was sent and before the server has answered. The transaction may be committed or not, and `DB.transaction` now says so, with an error that is also of the class it had before (`PgException`, `ServerException` or `TimeoutException`; `MySQLClientException`, `MySQLProtocolException` or `SocketException`). `attempts:` never runs the body again for it, `afterCommit` callbacks do not run, `afterRollback` callbacks do, and the event is `DbTransactionRolledBack` with this error. With `DB_PGSQL_CLIENT=package` too, where a connection that the server ended with a FATAL error gives a `PgException` whose `cause` is the `ServerException`. See [Database](docs/guide/database.md#when-nobody-knows-whether-it-committed).

- `RouteEntry.idempotent()`: when the transaction around the route, or one that the handler opened, ends with an `UnknownCommitException`, a repeat with the same `Idempotency-Key` does not run the handler, for as long as an answer is kept. Behind a transaction around the route it gets a `409` that says to find out first; it ran a second time before, and an order could be there twice.
- Media library: files of a media that was added in a transaction stay when nobody knows whether that was committed, and a warning in the log names them. They were deleted when the row was not there yet, while the server could still be at its `COMMIT`: the row then came without its file. The files of a media that was deleted in such a transaction stayed before too, and are named now.
- Permissions: after an `UnknownCommitException` every server reads roles and permissions again, as after a commit, and eight more times in the next four minutes, because the server can still be at its `COMMIT` when the first of them reads. A role that was taken away in such a transaction stayed in force on the other servers until `PERMISSION_CACHE_TTL` ended.

### Upgrade notes

- New public name in `package:daravel/daravel.dart` and `package:daravel/database.dart`: `UnknownCommitException`. An application that has a class of that name and imports both sees its own.
