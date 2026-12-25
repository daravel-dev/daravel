### Fixed

- SQLite: `attempts:` does not run a body again that has sent `COMMIT; BEGIN` when the database is busy after it. What was saved by the `COMMIT` was written a second time. PostgreSQL, MySQL and MariaDB have that since 1.33.0.
- SQLite: a body of `DB.transaction` whose last statement is a `COMMIT` is told success. The work was saved, and the caller got "cannot commit - no transaction is active".

### Added

- `dartisan upgrade`, when it moves a project to 1.34, names the files whose SQL may end a transaction (`COMMIT`, `ROLLBACK`, `ABORT`, `END`, `CALL`, `EXECUTE`), except tests and migrations.
- `BodyEnds`, `BodyEnd` and `SeenEnds` in `package:daravel/database_driver.dart`, for a database driver of a package: its executor can tell `DB.transaction` how the body ended the transaction, as the server says it. Without them the text of the statements counts.

### Upgrade notes

- Breaking: a body of `DB.transaction` that ends its transaction with SQL of its own is told success only when the last end is known to have saved what was open. After a `ROLLBACK` (`ABORT` on PostgreSQL), also in a script or as `ROLLBACK AND CHAIN`, `DB.transaction` throws a `StateError` that names the statement, the `DB.afterRollback` callbacks run and those of `DB.afterCommit` do not, and `attempts:` does not run the body again. The callbacks after a commit ran until now, queued jobs among them, for work that was not saved (on SQLite most such bodies got "cannot commit - no transaction is active"). The same goes for a `COMMIT` that PostgreSQL answered with `ROLLBACK`, for a procedure of MySQL or MariaDB or a block of MariaDB with a `ROLLBACK` that ended the transaction, and for a script whose error the body caught after a `ROLLBACK` in it had run. Only SQLite and `DB_PGSQL_CLIENT=package` cannot tell whether it had, when the script has a `BEGIN` too: there the error comes in both cases. The error does not say that nothing was saved: an earlier `COMMIT` stays, and so does what a script did after its `ROLLBACK`. What the body writes in a transaction that it began itself behind the `ROLLBACK` and left open (`ROLLBACK AND CHAIN`, `ROLLBACK; BEGIN`) is rolled back with the error; until now it was saved. To roll back, throw in the body, an exception of your own if the caller is to see no error, and catch that around `DB.transaction`. `ROLLBACK TO` a savepoint and migrations are as before. See [Database](docs/guide/database.md#ending-a-transaction-with-sql).
- New public names in `package:daravel/database_driver.dart`: `BodyEnds`, `BodyEnd` and `SeenEnds`. An application with a class of such a name that imports the library hides it there: `hide BodyEnd`.
