### Fixed

- PostgreSQL, MySQL and MariaDB: a query that waited `DB_CONNECT_TIMEOUT` for a connection of the pool while the database server was gone was told that no connection of the pool became free (`PoolExhaustedException`), as if `DB_POOL_SIZE` were too small. It now hears why the pool can open none, a `DatabaseUnreachableException` for a refused connection. That showed where a refusal takes long: on Windows, about two seconds, or behind a firewall that drops packets. A pool whose connections are in use says as before that none became free, and so does `DB_PGSQL_CLIENT=package`.
