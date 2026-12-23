### Fixed

- A savepoint the database refuses fails with a `QueryException`, as a query does, where it threw the driver's own exception. On PostgreSQL that is what a nested `DB.transaction`, or an update or delete with a limit, meets inside a transaction an earlier error has aborted.
