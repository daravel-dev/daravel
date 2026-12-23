### Fixed

- `DB.transaction` no longer reports success when a query its body started and did not await fails after the body has returned. This was so for every transaction on SQLite, for a nested one on MySQL and MariaDB, and on PostgreSQL for a value that cannot be sent. The level now waits for its own queries, rolls back and throws the error of the query, as a `QueryException`. The outer transaction may catch it and go on.

### Upgrade notes

- Breaking: a `DB.transaction`, nested or not, whose body returns with a query still running that then fails now rolls back and throws, where the rest was committed. `await` the queries of a transaction, and catch the error of one that may fail; `dartisan lint` (`unawaited_in_db_transaction`) finds the ones without. A query that code left behind starts after the body has returned throws a `StateError`, also while the transaction still waits for others. See [Database](docs/guide/database.md#querying).
