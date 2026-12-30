### Upgrade notes

- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a connection on which a procedure ran (`CALL`) is reset (`DISCARD ALL`, then its settings) when it comes back to the pool, for the procedure may have set something or taken a lock. A setting that a procedure makes no longer stays for later queries of that connection, and each query or transaction with a `CALL` costs those statements more. A function called in a `SELECT` is not seen: set in it with `SET LOCAL`, or `set_config(…, true)`.
- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a query that waits for a connection is told after `DB_CONNECT_TIMEOUT` in every case, also when a new connection is opening for it by then. It could wait for nearly twice as long, so under a full pool an error can come sooner than before.
- `package:daravel/database_driver.dart` has a new public name, `diagnosisLine`; hide it from the import where your driver has one of its own.

### Fixed

- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a statement that the server says nothing of before it is ready again has failed, and its connection is closed; it was taken for done, with 0 rows or those that had come. A `COMMIT` that is not confirmed so is an `UnknownCommitException`: it was told as committed.
- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a date word that the SQL has in two literals on two lines (`'no'` and `'w'` below it, which PostgreSQL joins) is read at each run, like `'now'` in one piece. A connection that kept the statement went on with the moment at which it had prepared it. A statement with more than three comments, or a very long one, behind a literal is not kept, for its literal may go on after them.
- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a `SET` or an advisory lock in a procedure (`CALL`) no longer stays on the pooled connection for the next request, nor does a lock when the procedure fails.
- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a statement that SQL has prepared (`PREPARE`) in a transaction that is rolled back is gone from the pooled connection. The next `PREPARE` of that name on it failed with `42P05`. The same goes for one that a `DO` has prepared before it failed.
- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): an advisory lock of the session that a statement took before it failed is given back. It was held for as long as the pooled connection lived.
- PostgreSQL (`DB_PGSQL_CLIENT=package`): bytes, lists and maps that are changed while their query waits for a connection are stored as they were in the call, as with `DB_PGSQL_CLIENT=daravel`; also those in a `TypedValue`.
- PostgreSQL (`DB_PGSQL_CLIENT=package`): when two columns of a result have one name, the last gives the type as well as the value. An enum behind a `macaddr` of the same name came as `6f:6b`.
- PostgreSQL, MySQL and MariaDB: an error of the callback `queryWaited` of the driver is logged as a warning, and is no longer the error of a query that is done. Nor is an error of the logger that is told of it (MySQL and MariaDB).
- PostgreSQL: a `connect()` of a `PostgresDriver` while another is under way waits for that one. The first failed with "Connection closed during connect()" before.
- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): `PostgresDriver.mayStillRun` says yes to the timeout of a read that shared its connection, which the server was not asked to stop.
- PostgreSQL (`DB_PGSQL_CLIENT=daravel`): a query that got the place of a closed connection after a wait no longer waits for the whole `DB_CONNECT_TIMEOUT` once more.
