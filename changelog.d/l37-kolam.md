### Fixed

- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a statement that the server says nothing of before it is ready again has failed, and its connection is closed; it was taken for done, with 0 rows or those that had come. A `COMMIT` that is not confirmed so is an `UnknownCommitException`: it was told as committed.
- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a date word that the SQL has in two literals on two lines (`'no'` and `'w'` below it, which PostgreSQL joins) is read at each run, like `'now'` in one piece. A connection that kept the statement went on with the moment at which it had prepared it.
