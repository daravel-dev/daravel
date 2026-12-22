### Upgrade notes

- Breaking: a transaction that a callback of a nested `DB.transaction` started (`DB.afterRollback`, and `afterCommit` in a `refreshDatabase` test) now rolls back with a `StateError` when it is still open but has run no query for ten seconds while work outside the callback waits for it, for example during a slow HTTP call. Before, that work waited as long as it took, or for ever when each waited for the other. Make the call before that transaction, or start the transaction after the one around it has ended.
- A query of a transaction no longer waits for the callbacks of a nested one that has ended, only for nested ones called before it and those the callbacks opened. Code that relied on such a query to come after the callbacks (a unique job pushed again, whose lock a callback gives back) should await the nested transaction.

### Fixed

- A transaction no longer hangs when a callback of a nested one (`DB.afterRollback`, and `afterCommit` in a `refreshDatabase` test) waits for a query that the body called before the next nested one, for a `Cache.remember` that the body has begun, or for a listener or a server that a test started and that uses the database. A transaction that such a callback starts without awaiting it, and that waits for a query called before it, ends too: it did in 1.29.2 and hung since 1.29.3. A callback that waits for the next nested transaction, or for a query called after that one, still never ends.
