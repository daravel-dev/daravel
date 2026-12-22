### Upgrade notes

- MySQL and MariaDB: `DB.statement('START TRANSACTION')` or `SET autocommit = 0` followed by queries of their own and a `COMMIT` or `ROLLBACK` worked by chance with a pool of one connection. The first call now closes its connection, so the queries after it commit one by one and a later `ROLLBACK` undoes nothing. Use `DB.transaction`; the log warns once.

### Fixed

- MySQL and MariaDB: a statement outside `DB.transaction` that leaves a transaction open (a procedure that fails or returns before its `COMMIT`, a script without one) no longer hands it, with its locks, to the next query of the pool. The connection is closed, which rolls the transaction back, and the log says so once. The same goes for a connection whose autocommit was turned off by a query; one opened that way (`init_commands`) stays as it was. On PostgreSQL such a statement already failed and was rolled back.
