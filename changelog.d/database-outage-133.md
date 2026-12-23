### Added

- `DatabaseUnreachableException`, a `QueryException`: what a query or the start of a transaction throws when the database server is gone (refused, reset or lost connections, PostgreSQL's `57P01`, `57P02`, `57P03` and `53300`, MySQL's and MariaDB's 1040, 1053 and lost connections). A driver of your own says which of its errors mean that with `UnreachableErrors`.
- `UnknownWriteException`, a `QueryException`: what a write outside a transaction throws whose connection was lost after it was sent. It may have run, so the answer is a `500` without `Retry-After`, with one log line a second as for an outage.

### Changed

- The same error at the same place is logged up to five times a second with its stack trace; beyond that it is one line a second that counts the others as `suppressed` and has the stack trace once a minute. Every request that failed had a line with a stack trace: a database that was down for 20 seconds wrote 204 to 256 MB of log at 2,000 requests a second. Reporters (`e.report`) still hear of each.
- The one line a second of an outage (a full pool, a cache or a database that is gone) has the stack trace once a minute while the outage lasts, not in each line, and there is one for each database connection.

### Upgrade notes

- Breaking: a request that meets a database that is gone is answered `503` with `Retry-After` and `{"message": "Service Unavailable"}`, where it was a `500`. An alert on `500` no longer sees that outage: count `503` as well, or watch `/up/ready`. After a `503` nothing of the failed statement, or of its transaction, is saved, so a client may repeat it. A write whose connection was lost after it was sent outside a transaction, or a `COMMIT` without an answer, may have happened and stays a `500` without `Retry-After`. So do a wrong password, an unknown database and a wrong host name. `e.render<DatabaseUnreachableException>((error, request) => Response.json({'message': 'Server Error'}, status: 500))` brings the `500` back.
- Breaking: code that catches the driver's own error (`SocketException`, `ServerException`, `MySQLClientException`) around `DB.connection()`, the first query of a process or the start of a `DB.transaction` does not see it for a server that is gone: it is the `previous` of a `DatabaseUnreachableException`. `on QueryException` now catches these as well, also where it was written for a refused statement only (`git grep -n "on SocketException"`).
- An alert that counts log lines sees fewer: add `suppressed` to the count. The `request_id` of a request that was only counted is in the access log, not in the error log.
- An error page of your own that answers `500` to every error it does not know should name `DatabaseUnreachableException` beside `PoolExhaustedException` (guide: Responses, "An error page of your own").
- New public names: `DatabaseUnreachableException`, `UnknownWriteException`, `UnreachableErrors`, `OpenTransaction` (`database_driver.dart`), `PostgresDriver.unreachableCodes`, `PostgresDriver.isUnreachable`, `PostgresDriver.hasEnded`, `MySqlDriver.unreachableCodes`, `MySqlDriver.isUnreachable`, `MySqlDriver.hasEnded`, `QueryExceptionExecutor.unreachable`.
