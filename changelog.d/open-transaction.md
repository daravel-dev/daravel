### Changed

- Breaking: on MySQL and MariaDB a call outside `DB.transaction` that leaves a transaction open now fails with a `QueryException`, and the transaction is rolled back: `DB.statement('START TRANSACTION')`, a script without its `COMMIT`, a procedure that returns before its own. Before, the call succeeded and the next query of the pool got the open transaction with its locks, so its `BEGIN` committed what was left. PostgreSQL already refused it, so the call now fails on both. A connection that `init_commands` open with autocommit off stays as it was.
- Breaking: on MySQL and MariaDB a query that turns autocommit off (`SET autocommit = 0`) no longer changes it for the queries after it: its connection is closed instead of going back to the pool, and the log says so once.

### Upgrade notes

- MySQL and MariaDB: `START TRANSACTION`, queries and `COMMIT` or `ROLLBACK` in calls of their own worked by chance with a pool of one connection. Put them in `DB.transaction`, or in one `DB.unprepared` script. After a `SET autocommit = 0` in a call of its own each later query commits by itself, and a `ROLLBACK` undoes nothing.

### Fixed

- MySQL and MariaDB: a procedure that fails inside a transaction of its own (`DB.statement('CALL p()')`) no longer leaves it, with its locks, to the next query of the pool.
