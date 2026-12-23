### Fixed

- A connection knows its own transaction inside one on another connection, as in Laravel. In `DB.transaction(() => DB.transaction(body, connection: 'legacy'))`, queries of `body` on the default connection are part of the outer transaction, and a `DB.transaction` on it is a savepoint there. Those queries went outside the transaction, where they stayed after its rollback and did not see its rows, and on SQLite or with a pool of one they waited for the outer transaction for ever. `DB.inTransaction`, `DB.transactionLevel()`, after-commit work, time limits and locks in a database store follow the same rule.
- A savepoint that the body of a transaction on another connection opened in the outer transaction ends with that body. After a `timeout:` or a cancel of `DB.transaction(..., connection: 'legacy')`, it is rolled back, the outer transaction goes on, and nothing the body still asks reaches it.
- `attempts:` of a transaction retries only for an error of its own connection, also in the wrapper of a test. A deadlock on the outer connection goes on to the outer transaction, whose `attempts:` decide. The error codes of PostgreSQL count only on PostgreSQL.
- A query of a body that was given up while it waited for a connection, or for its turn on SQLite, is not sent any more.
- SQLite: after an error at which SQLite rolls the transaction back by itself (`INSERT OR ROLLBACK`, a full disk), a body that catches the error can no longer write. What it wrote then was committed at once, outside any transaction, and stayed although `DB.transaction` failed.
- `Queue.dispatch(job).ignore()` in a transaction inside one on another connection leaves both committed when the job could not be queued, as on one connection.
- Two SQLite connections used one inside the other no longer fail with "A query ran after its transaction finished".
- `daravel_pulse`: a dashboard read of a storage or queue wrapper of the application is a savepoint in each open transaction, not only in one.

### Upgrade notes

- Breaking: in a transaction on another connection inside `DB.transaction`, queries, models, the `database` cache, locks and the `database` queue on the connection of the outer transaction are now part of that one: they roll back with it, and other connections see them once it commits. A row that must stay whatever happens to the outer transaction (an audit line, a counter) needs a connection of its own, or must be written after it.
- Breaking: `DB.transaction(attempts:)` no longer runs its body again for a deadlock on another connection, one that a query or a transaction of the body had there. Give that transaction `attempts:` of its own.
- Breaking: `DB.inTransaction` and `DB.transactionLevel()` count the outer transaction there. They said false and 0. A `DB.transaction(..., attempts: 3)` there is a savepoint, which is not retried by itself.
- Breaking: work in the inner transaction that names the connection of an outer one that is over (its `timeout:` passed, or its body returned without waiting) throws `TransactionTimeoutException` or a `StateError`. It ran outside any transaction. So does work of an inner body that has ended itself, while the outer transaction is still open.
- Breaking: a body that was given up (its `timeout:` passed, or it was cancelled) gets that error from every connection it asks. On one without a transaction its queries still ran. Work in `CancellationToken.uncancellable` still does, so locks are given back. Write what must be kept, such as a log line, after `DB.transaction` has thrown.
- Breaking: a unique lock in the database that was taken there goes with a rollback of the outer transaction, as in Laravel. A job that was already pushed to a queue outside that database is then not protected against a second dispatch.
