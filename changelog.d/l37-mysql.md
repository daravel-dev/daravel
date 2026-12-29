### Fixed

- MySQL and MariaDB: a query outside a transaction that has to wait for a connection of the pool keeps the values it was called with. It read the list of its bindings once a connection was free: a caller that reused the list, or cleared it, had an update of one row run on another, or run twice, and both calls reported success.
- MySQL and MariaDB: closing a connection (`app.shutdown()`, a worker that ends) also ends a statement the server never answers, once the time to finish (`DB_QUERY_TIMEOUT`, or 30 seconds) is up. Its connection stayed open and its caller waited for ever, as did those that waited for a connection.
- MySQL and MariaDB: requests that gave up waiting for a connection of the pool (`PoolExhaustedException`) are let go at once. Each stayed in memory, with all that belonged to it, until some connection was free again: for as long as a long transaction held the last one, the process grew with every request.
- MySQL and MariaDB: a query past its time limit no longer leaves a second connection open when the server does not answer to its `KILL QUERY` (`statement_timeout_mode` `client`, and work that is cancelled). Each such query kept one, for as long as the process ran.
- MySQL and MariaDB: `dartisan migrate` ends with an error when the server stops answering while the lock of a migration is taken, and a migration that is committed is reported so when the server does not answer to the release of its lock. Both waited for ever.
- MySQL and MariaDB, inside `DB.transaction`: a `SELECT` behind a comment (`/* report */ SELECT …`) ends five seconds after `DB_QUERY_TIMEOUT` when the server answers nothing any more, as one without a comment did. It waited for ever, with its connection.
- MySQL: a process that goes on while its server is upgraded from 5.7 to 8 connects again. With `DB_STRICT=true` it asked each new connection for the `sql_mode` of 5.7 (`NO_AUTO_CREATE_USER`), which MySQL 8 refuses, until the process was started again.
- MySQL and MariaDB: a `SET time_zone` of the application no longer reaches the next request that gets the connection. That one's `TIMESTAMP` values were stored off by the offset, and read back as if nothing were wrong.

### Upgrade notes

- MySQL and MariaDB: `DB.statement("SET time_zone = '…'")` outside `DB.transaction` no longer has an effect on later queries: its connection is closed after it, and the log says so once. Before, it held for whichever requests got that connection. Set `DB_TIMEZONE` for every connection, or run the `SET` and what needs it in one `DB.transaction` or one `DB.unprepared` script.
