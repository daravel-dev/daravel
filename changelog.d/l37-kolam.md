### Fixed

- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a statement that the server says nothing of before it is ready again has failed, and its connection is closed; it was taken for done, with 0 rows or those that had come. A `COMMIT` that is not confirmed so is an `UnknownCommitException`: it was told as committed.
