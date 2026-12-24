### Changed

- With `DARAVEL_ENGINE=native`, up to eight short reads use one database connection when the whole pool is taken: `DB_PGSQL_SHARED_READS` and `DB_MYSQL_SHARED_READS` default to `8` there. A number of your own wins, `0` turns it off, and with `dart:io` nothing changes. Behind ProxySQL or MaxScale and on Aurora the default does not share. `dartisan doctor` says how many share, and why ([Database](https://github.com/daravel-dev/daravel/blob/main/docs/guide/database.md#short-reads-that-share-a-connection)).

### Fixed

- PostgreSQL, MySQL and MariaDB: with shared reads, a read that was short before and is slow this time (another value, a lock) no longer keeps up to seven others waiting for as long as it runs. After 50 ms, when another connection gets on, it is cancelled, which undoes it, and runs once more, alone.

### Upgrade notes

- If you serve with `DARAVEL_ENGINE=native`: short reads share a connection when the pool is taken. Set `DB_PGSQL_SHARED_READS=0` or `DB_MYSQL_SHARED_READS=0` when a view, an operator or a cast in your queries calls a function of your own that writes, takes a lock or changes a setting. On MySQL and MariaDB a connection that is lost (a `KILL`, a restart) then fails up to eight reads instead of one, and a migration that renames a column or changes its type on a live server can fail the reads on their way, up to eight for each connection. Behind Amazon RDS Proxy, where this was not tried, set `DB_MYSQL_SHARED_READS=0`. With `dart:io` there is nothing to do.
