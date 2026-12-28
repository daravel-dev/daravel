### Upgrade notes

- MySQL and MariaDB: a `COMMIT` that has no answer after `DB_QUERY_TIMEOUT` and five seconds is an `UnknownCommitException`, and its connection is closed. It was waited for as long as it took. Raise `DB_QUERY_TIMEOUT` where one can take longer, behind a backup that holds `FLUSH TABLES WITH READ LOCK` for example.
- MySQL and MariaDB: a `SELECT` in a transaction, and on MariaDB a write, that has no answer by then loses its connection too, as outside a transaction, and the transaction with it. The server stops such a statement earlier, but not where the application sets a longer `max_execution_time` or `max_statement_time` in `onConnectionOpen`, nor, on MySQL, a `SELECT` of a stored function that writes. Raise `DB_QUERY_TIMEOUT` there, or give the statement a hint: `/*+ MAX_EXECUTION_TIME(600000) */`.

### Fixed

- MySQL and MariaDB: a transaction whose connection goes silent, as after a host vanished or a firewall forgot the connection, ends `DB_QUERY_TIMEOUT` and five seconds later, and the pool has its place back. It waited without end when the silence came at the `START TRANSACTION`, at the `COMMIT` or before a statement without bindings, and with the timeouts of the server, the default, also at a `SELECT`, at a savepoint and, on MariaDB, at a write. A write on MySQL, a `CALL`, an `ALTER TABLE`, a script or the rollback of a nested transaction may be at work for long, so that one is still waited for.
- MySQL and MariaDB, with `statement_timeout_mode` at `client`: the rollback of a nested transaction that took longer than `DB_QUERY_TIMEOUT` and five seconds lost the outer transaction, because the connection was closed in the middle of it. It is waited for now.
