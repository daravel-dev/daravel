### Fixed

- MySQL and MariaDB: with `DB_MYSQL_SHARED_READS`, a connection is closed, and not given to the next caller, when a `KILL QUERY` for a slow read on it was sent and the connection of that `KILL` ended before the answer: it could still have stopped the next caller's statement. Found with a model in TLA+ of the shared reads (`packages/daravel_mysql/test_models/shared_reads`).
