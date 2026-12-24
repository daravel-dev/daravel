### Fixed

- PostgreSQL: a transaction whose `COMMIT` was never sent, since the cancel of a statement before it did not get through, fails with that reason and not with an `UnknownCommitException`.
- PostgreSQL: `COMMIT AND CHAIN` or `ROLLBACK AND CHAIN`, or a script such as `ROLLBACK; BEGIN`, in a `DB.transaction` inside another is an error again, as in 1.32 and with `DB_PGSQL_CLIENT=package`: the savepoint of the inner one is gone. Since 1.33.0 the inner one was told success.

### Upgrade notes

- Breaking: a body of `DB.transaction` that has ended its transaction with a `ROLLBACK` sent as SQL (`ABORT` on PostgreSQL), also in a script, as its last statement or as `ROLLBACK AND CHAIN`, is not told success any more, on PostgreSQL, MySQL, MariaDB and SQLite. `DB.transaction` throws a `StateError` that names the statement, the `DB.afterRollback` callbacks run and those of `DB.afterCommit` do not, and `attempts:` does not run the body again. Until now the callbacks after a commit ran, queued jobs among them, for work that was not saved. To roll back, throw in the body, an exception of your own if the caller is to see no error, and catch that around `DB.transaction`. `ROLLBACK TO` a savepoint, a body that sent `COMMIT` before, and migrations are as before. See [Database](docs/guide/database.md#ending-a-transaction-with-sql).
