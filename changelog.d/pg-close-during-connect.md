### Fixed

- PostgreSQL: closing the driver (`PostgresDriver.close()`) while `connect()` runs no longer leaves an open pool behind it. `package:postgres` cannot end a connect under way, so it runs on, up to `DB_CONNECT_TIMEOUT`. When it arrives after the close, the driver closes the pool it opened, and `connect()` fails with a `StateError` (`Connection closed`). Before, that `connect()` succeeded and the driver kept the pool, still open, after `close()`.
