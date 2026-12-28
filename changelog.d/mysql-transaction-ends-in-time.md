### Upgrade notes

- MySQL and MariaDB: a `COMMIT` that has no answer after `DB_QUERY_TIMEOUT` and five seconds is an `UnknownCommitException`, and its connection is closed. It was waited for as long as it took. Raise `DB_QUERY_TIMEOUT` where one can take longer, behind a backup that holds `FLUSH TABLES WITH READ LOCK` for example.

### Fixed

- MySQL and MariaDB: a transaction whose connection goes silent, as after a host vanished or a firewall forgot the connection, ends `DB_QUERY_TIMEOUT` and five seconds later, and the pool has its place back. It waited without end when the silence came at the `START TRANSACTION`, at the `COMMIT` or before a statement without bindings, and with the timeouts of the server, the default, also at a `SELECT`, at a savepoint and, on MariaDB, at a write. A write on MySQL, a `CALL`, an `ALTER TABLE` or a script may be at work for long, so that one is still waited for.
