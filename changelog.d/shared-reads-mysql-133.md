### Added

- `daravel_mysql`: `DB_MYSQL_SHARED_READS` (`shared_reads` in a connection's options, `MySqlDriver(sharedReads:)`) sends up to that many short reads that wait for a connection in one write. Off by default. Only a plain `SELECT` with bindings outside a transaction, short before and prepared on that connection, goes along. A lost connection fails all the reads on it, and none is sent again. Refused behind ProxySQL and MaxScale and on Aurora ([Database](https://github.com/daravel-dev/daravel/blob/main/docs/guide/database.md#short-reads-in-one-write-on-mysql-and-mariadb)).
