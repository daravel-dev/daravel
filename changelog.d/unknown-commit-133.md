### Added

- `UnknownCommitException`: a connection to PostgreSQL, MySQL or MariaDB that is lost after `COMMIT` was sent and before the server has answered. The transaction may be committed or not, and `DB.transaction` now says so, with an error that is also of the class it had before (`PgException`, `ServerException` or `TimeoutException`; `MySQLClientException`, `MySQLProtocolException` or `SocketException`). `attempts:` never runs the body again for it, `afterCommit` callbacks do not run, `afterRollback` callbacks do, and the event is `DbTransactionRolledBack` with this error. See [Database](docs/guide/database.md#when-nobody-knows-whether-it-committed).

### Upgrade notes

- New public name in `package:daravel/daravel.dart` and `package:daravel/database.dart`: `UnknownCommitException`. An application that has a class of that name and imports both sees its own.
