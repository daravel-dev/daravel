### Upgrade notes

- `package:daravel/database_driver.dart` has two new names: `EndsQueries` and `QueryEnding`. A driver of your own with a class of the same name hides it in the import.

### Added

- Database drivers: a driver of your own can take what the framework does behind a query, the end of a wait's mark and the `QueryException`, into the callback that waits for its answer, and so spare each query a future: `EndsQueries` and `QueryEnding` in `package:daravel/database_driver.dart`. One that does not is used as before.

### Changed

- PostgreSQL, MySQL and MariaDB: a query costs the framework less between the query builder and the socket. A request that reads one bound model takes about 6 % fewer processor instructions on PostgreSQL and about 8 % fewer on MySQL, one that updates a row about 5 % and 7 %. The clock is asked without leaving compiled code, a message to PostgreSQL is written straight into the bytes that go out, the columns of a known MySQL statement are compared as one block, and an answer passes through fewer futures on its way to the caller. What is sent, the errors, the limits and the order of queries are the same.
