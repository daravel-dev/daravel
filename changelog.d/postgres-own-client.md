### Added

- PostgreSQL: a connection keeps the statements it runs often prepared on the server, up to `DB_STATEMENT_CACHE_SIZE` of them (100 by default, `0` for none), so the server does not parse them again. Nothing is kept behind PgBouncer or another pooler, which the driver finds out by itself, and a statement whose table has changed is prepared again.
- PostgreSQL: `DB_PGSQL_CLIENT` (`client` in a connection's options, `PostgresDriver(client:)`) chooses the code that sends the queries: `daravel`, the default, or `package` for `package:postgres`, as before.
- PostgreSQL: `DB_REQUIRE_AUTH` (`require_auth` in a connection's options and in `DB_URL`, `PostgresDriver(requireAuth:)`) names the logins the server may ask for, as libpq's `require_auth`: `scram-sha-256`, `md5`, `password`, `none`. `DB_REQUIRE_AUTH=scram-sha-256` keeps somebody between the application and the server from asking for something weaker. `DB_URL` also takes `statement_cache_size` for PostgreSQL.

### Changed

- PostgreSQL: queries and transactions go through a client of Daravel's own, which sends a query in one write and reads its reply in one pass. A page of 50 rows with its count and its relation costs about half the CPU. A query that a request or a job leaves running when it has ended in time now has the query timeout as its limit, however late it was started. Values, errors, transactions and the pool behave as before, but for a transaction whose body returns with a statement still running that then cannot be sent: it is rolled back and throws, where the others were committed. `LISTEN` and the migration lock stay with `package:postgres`.

### Upgrade notes

- Breaking: PostgreSQL: a server that asks for the password in clear text (`password` in `pg_hba.conf`, `auth_type = plain` of PgBouncer) no longer gets it over a connection without TLS, unless it is on a loopback address or a Unix socket. The connection fails before the password is sent, and the error names both ways out: TLS (`DB_SSLMODE=require` or `verify-full`), or `DB_REQUIRE_AUTH=password`. SCRAM and md5 are as before. See [Database](docs/guide/database.md#how-postgresql-may-ask-for-the-password).
- PostgreSQL: a column that changes its type while the application runs can fail one transaction for each connection, with `0A000` or an error about the type, because the connection keeps statements made for the old one. Queries outside a transaction are prepared again and answered. `DB_STATEMENT_CACHE_SIZE=0` during the change avoids it. New and dropped columns are not affected. See [Database](docs/guide/database.md#the-postgresql-client).
- PostgreSQL: a connection that keeps statements sets `plan_cache_mode` to `force_custom_plan` for its session, so that a query is planned for its values, as before. A setting of the role or the database stays.
- New name in `package:daravel/daravel.dart` and `database.dart`: `PostgresClient`. An application with a class of that name hides one of the two in its import.
