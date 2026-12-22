### Upgrade notes

- Breaking: a transaction that a callback of a nested `DB.transaction` started (`DB.afterRollback`, and `afterCommit` in a `refreshDatabase` test) now rolls back with a `StateError` when it is still open but has run no query for ten seconds while work outside the callback waits for it, for example during a slow HTTP call. Before, that work waited as long as it took, or for ever when each waited for the other. Make the call before that transaction, or start the transaction after the one around it has ended.
- Breaking: a nested `DB.transaction` starts after ten seconds beside the callbacks of the one before it (`DB.afterRollback`, and `afterCommit` in a `refreshDatabase` test), unless a transaction they started is open. It waited until they had ended. When such a callback then needs the connection, and the nested one has run no query for ten seconds, it rolls back with a `StateError`: it may be waiting for the one before it. Await that one before you start the next.
- A query of a transaction no longer waits for the callbacks of a nested one that has ended, only for nested ones called before it and those the callbacks opened.

### Fixed

- A transaction no longer hangs when a callback of a nested one (`DB.afterRollback`, and `afterCommit` in a `refreshDatabase` test) waits for work that was itself waiting for that nested one: a query or a `Cache.remember` of the body, or the next nested transaction. The same holds for a transaction the callback starts without awaiting it, which ended in 1.29.2 and hung since 1.29.3.
