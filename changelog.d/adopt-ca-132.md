### Changed

- On MySQL and MariaDB, a `DB.transaction` that sets `foreign_key_checks`, `unique_checks`, `check_constraint_checks` or `sql_mode` (also in a script run with `DB.unprepared`) has its connection closed when it ends, instead of given back to the pool: the setting ends with the transaction, whether that commits, fails, times out or is cancelled. A `SET` of one of these four outside `DB.transaction` stays on its connection, as before; one that turns autocommit off does not (see the upgrade notes).

### Upgrade notes

- Breaking: on PostgreSQL, `DB_SSLROOTCERT` without `DB_SSLMODE` (and `sslrootcert` without `sslmode` in `DB_URL` or `ConnectionConfig.fromUrl`) means `verify-full`, as on MySQL and MariaDB: the connection is encrypted, and the certificate of the server has to be from that CA and name the host. It was a connection without TLS, and nothing said so. `DB_SSLMODE=disable` keeps that, and the error of a refused connection names both settings. A Unix socket stays without TLS. `ConnectionConfig.fromUrl` reads a MySQL or MariaDB URL the same way now; `DB_URL` did already.

### Fixed

- `dartisan adopt` takes over how the Laravel application connects to its database: the CA (`MYSQL_ATTR_SSL_CA`, `sslrootcert`), `sslmode`, the client certificate of PostgreSQL and `DB_URL`, as `config/database.php` and the `.env` set them. Until now it copied `DB_SSLMODE` alone. It runs no PHP: it reads plain values, `env('KEY')` and `env('KEY', 'default')`. It names what it cannot take over, with the setting to make. Where the mode is not known it writes `DB_SSLMODE=verify-full`, unless this project sets a mode. A stricter mode of this project stays, also one in its `DB_URL`, and so do `public_key_retrieval` and `server_public_key` there; the database check connects with the settings it writes. Laravel's `sslmode` `prefer`, which Daravel does not have, becomes `require` when the server has TLS.
- `DatabaseTransfer` turns foreign key checks on again when it fails, on MySQL and MariaDB. They stayed off on the pooled connection, whose later writes the server then did not check. `dartisan db:transfer` was not affected: it closes its connections at the end.
- The `db_query` tool of `dartisan mcp:serve` leaves SQLite writable when the query is cancelled between two of its statements.
