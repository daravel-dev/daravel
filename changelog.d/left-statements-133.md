### Fixed

- `DB.transaction` no longer reports success when a query its body started and did not await fails after the body has returned. This was so for every transaction on SQLite, for a nested one on MySQL and MariaDB, and on PostgreSQL for a value that cannot be sent. The level now waits for its own queries, rolls back and throws the error of the query, as a `QueryException`. The outer transaction may catch it and go on.

### Upgrade notes

- Breaking: a `DB.transaction`, nested or not, whose body returns with a query still running that then fails now rolls back and throws, where the rest was committed. `await` the queries of a transaction, and catch the error of one that may fail; `dartisan lint` (`unawaited_in_db_transaction`) finds the ones without. The transaction also takes the queries that follow directly from those, for ten seconds; then it refuses more and rolls back. See [Database](docs/guide/database.md#querying).
