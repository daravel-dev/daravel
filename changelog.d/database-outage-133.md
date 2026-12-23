### Added

- `DatabaseUnreachableException`, a `QueryException`: what a query or the start of a transaction throws when the database server is gone (refused, reset or lost connections, PostgreSQL's `57P01`, `57P02`, `57P03` and `53300`, MySQL's and MariaDB's 1040, 1053 and lost connections). A driver of your own says which of its errors mean that with `UnreachableErrors`.

### Changed

- The same error at the same place is logged up to five times a second with its stack trace; beyond that it is one line a second that counts the others as `suppressed` and has the stack trace once a minute. Every request that failed had a line with a stack trace: a database that was down for 20 seconds wrote 204 to 256 MB of log at 2,000 requests a second. Reporters (`e.report`) still hear of each.
- The one line a second of an outage (a full pool, a cache or a database that is gone) has the stack trace once a minute while the outage lasts, not in each line, and there is one for each database connection.

### Upgrade notes

- Breaking: a request that meets a database that is gone is answered `503` with `Retry-After` and `{"message": "Service Unavailable"}`, where it was a `500`. An alert on `500` no longer sees that outage: count `503` as well, or watch `/up/ready`. A client that repeats a `503` by itself now repeats these too: a write outside a transaction may already be there, so keep writes in a transaction and give such routes `.idempotent()`. A wrong password, an unknown database, a wrong host name and a `COMMIT` whose answer never came stay a `500`. `e.render<DatabaseUnreachableException>((error, request) => Response.json({'message': 'Server Error'}, status: 500))` brings the `500` back.
- Breaking: code that catches the driver's own error (`SocketException`, `ServerException`, `MySQLClientException`) around `DB.connection()`, the first query of a process or the start of a `DB.transaction` does not see it for a server that is gone: it is the `previous` of a `DatabaseUnreachableException`. `on QueryException` now catches these as well, also where it was written for a refused statement only (`git grep -n "on SocketException"`).
- An alert that counts log lines sees fewer: add `suppressed` to the count. The `request_id` of a request that was only counted is in the access log, not in the error log.
- An error page of your own that answers `500` to every error it does not know should name `DatabaseUnreachableException` beside `PoolExhaustedException` (guide: Responses, "An error page of your own").
- New public names: `DatabaseUnreachableException`, `UnreachableErrors`, `PostgresDriver.unreachableCodes`, `PostgresDriver.isUnreachable`, `MySqlDriver.unreachableCodes`, `MySqlDriver.isUnreachable`, `QueryExceptionExecutor.unreachable`.
