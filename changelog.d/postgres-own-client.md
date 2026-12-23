### Added

- PostgreSQL: a connection keeps the statements it runs often prepared on the server, up to `DB_STATEMENT_CACHE_SIZE` of them (100 by default, `0` for none), so the server does not parse them again. Nothing is kept behind PgBouncer or another pooler, which the driver finds out by itself, and a statement whose table has changed is prepared again.
- PostgreSQL: `DB_PGSQL_CLIENT` (`client` in a connection's options, `PostgresDriver(client:)`) chooses the code that sends the queries: `daravel`, the default, or `package` for `package:postgres`, as before.

### Changed

- PostgreSQL: queries and transactions go through a client of Daravel's own, which sends a query in one write and reads its reply in one pass. A page of 50 rows with its count and its relation costs about 40 % less CPU, its three queries alone about half. Values, errors, transactions and the pool behave as before; `LISTEN` and the migration lock stay with `package:postgres`.

### Upgrade notes

- PostgreSQL: with statements kept on the server, a query can get a generic plan after it has run some times. If one becomes slow, set `plan_cache_mode = force_custom_plan` for the role, or `DB_STATEMENT_CACHE_SIZE=0`. See [Database](docs/guide/database.md#the-postgresql-client).
