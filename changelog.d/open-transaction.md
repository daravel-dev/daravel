### Fixed

- MySQL and MariaDB: a statement outside `DB.transaction` that leaves a transaction open (a procedure that fails or returns before its `COMMIT`, a script without one) no longer hands it, with its locks, to the next query of the pool. The connection is closed, which rolls the transaction back, and the log says so once. The same goes for a connection whose autocommit was turned off by a query; one opened that way (`init_commands`) stays as it was. On PostgreSQL such a statement already failed and was rolled back.
