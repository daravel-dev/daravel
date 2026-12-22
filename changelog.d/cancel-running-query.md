### Added

- With `HTTP_CANCEL_ON_TIMEOUT=enforce`, the query a request is in at its timeout is stopped on PostgreSQL, MySQL and MariaDB, and its connection serves the next request. It ran to its end before, up to `DB_QUERY_TIMEOUT` (#845).
- `CancellationToken.remaining` is the time the current job, or request with `enforce`, has left: for a client that takes a timeout of its own (#845).

### Changed

- The query a job is in at its `timeout` is stopped on PostgreSQL, MySQL and MariaDB, whatever `HTTP_CANCEL_ON_TIMEOUT` says (#845).

### Fixed

- Work that was cancelled while it waited for a connection of the pool, or for a SQLite transaction of somebody else, does not run its query once it gets its turn (#845).

### Upgrade notes

- New public name: `CancellationToken.remaining` (#845).
