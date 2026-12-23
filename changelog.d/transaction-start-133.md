### Changed

- `DB.transaction` on PostgreSQL costs fewer round trips. `BEGIN` and `SAVEPOINT` go to the server with the first statement after them, and `RELEASE SAVEPOINT` with the next one: a transaction of one statement takes two round trips instead of three, one in a savepoint two instead of five, and one without a statement none.

### Upgrade notes

- In a `DB.transaction` on PostgreSQL, `now()` and `CURRENT_TIMESTAMP` are the time of the first statement, not of the call, and `idle_in_transaction_session_timeout` counts from there. Read the time with a first statement of its own where the start matters, or set `DB_PGSQL_CLIENT=package`, which sends `BEGIN` by itself.
- When PostgreSQL refuses a `BEGIN`, `SAVEPOINT` or `RELEASE SAVEPOINT`, the statement it went with throws that error, and no longer `DB.transaction` itself. The whole transaction rolls back and the outermost `DB.transaction` throws, also when a body caught the error. The same holds for a pooled connection that died unnoticed: the body has then run up to its first statement.
- The time that `DB.listen` and the slow query log give for the first statement of a transaction or savepoint on PostgreSQL now includes the `BEGIN` or `SAVEPOINT` in front of it.
