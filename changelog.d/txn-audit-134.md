### Fixed

- SQLite: `attempts:` does not run a body again that has sent `COMMIT; BEGIN` when the database is busy after it. What was saved by the `COMMIT` was written a second time. PostgreSQL, MySQL and MariaDB have that since 1.33.0.
- SQLite: a body of `DB.transaction` whose last statement is a `COMMIT` is told success. The work was saved, and the caller got "cannot commit - no transaction is active".

### Upgrade notes

- Breaking: a body of `DB.transaction` that ends its transaction with SQL of its own is told success only when the last end is known to have saved what was open. After a `ROLLBACK` (`ABORT` on PostgreSQL), also in a script or as `ROLLBACK AND CHAIN`, `DB.transaction` throws a `StateError` that names the statement, the `DB.afterRollback` callbacks run and those of `DB.afterCommit` do not, and `attempts:` does not run the body again. The callbacks after a commit ran until now, queued jobs among them, for work that was not saved. The same goes for a `COMMIT` that PostgreSQL answered with `ROLLBACK`, for a procedure of MySQL or MariaDB that ended the transaction, and for a script with a `ROLLBACK` whose error the body caught. The error does not say that nothing was saved: an earlier `COMMIT` stays, and so does what a script did after its `ROLLBACK`. To roll back, throw in the body, an exception of your own if the caller is to see no error, and catch that around `DB.transaction`. `ROLLBACK TO` a savepoint and migrations are as before. See [Database](docs/guide/database.md#ending-a-transaction-with-sql).
