### Added

- With `HTTP_CANCEL_ON_TIMEOUT=enforce`, the query a request is in at its timeout is stopped on PostgreSQL, MySQL and MariaDB, and its connection serves the next request. It ran to its end before, up to `DB_QUERY_TIMEOUT` (#845).
- `CancellationToken.remaining` is the time the current job, or request with `enforce`, has left: for a client that takes a timeout of its own (#845).

- An MCP tool call whose HTTP request passes its timeout is cancelled with `HTTP_CANCEL_ON_TIMEOUT=enforce`, as if the client had cancelled it (#845).

### Changed

- The query a job is in at its `timeout` is stopped on PostgreSQL, MySQL and MariaDB, whatever `HTTP_CANCEL_ON_TIMEOUT` says (#845).

### Fixed

- Work that was cancelled while it waited for a connection of the pool, or for a SQLite transaction of somebody else, does not run its query once it gets its turn (#845).

### Upgrade notes

- Breaking: on MySQL and MariaDB the query of a job past its `timeout` is stopped with `KILL QUERY` over a second connection, also with `statement_timeout_mode` `server`, which needed none before: leave the servers room for one more connection. It is sent only when that connection reaches the server that runs the query; otherwise the query's own connection is closed (#845).
- New public name: `CancellationToken.remaining` (#845).
