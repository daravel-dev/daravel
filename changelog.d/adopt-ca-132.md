### Changed

- On MySQL and MariaDB, a `DB.transaction` that sets `foreign_key_checks`, `unique_checks`, `check_constraint_checks` or `sql_mode` (also in a script run with `DB.unprepared`) has its connection closed when it ends, instead of given back to the pool: the setting ends with the transaction, whether that commits, fails, times out or is cancelled. A `SET` outside `DB.transaction` stays on its connection, as before.

### Fixed

- `DatabaseTransfer` turns foreign key checks on again when it fails, on MySQL and MariaDB. They stayed off on the pooled connection, whose later writes the server then did not check. `dartisan db:transfer` was not affected: it closes its connections at the end.
- The `db_query` tool of `dartisan mcp:serve` leaves SQLite writable when the query is cancelled between two of its statements.
