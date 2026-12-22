### Upgrade notes

- A nested `DB.transaction` waits at most ten seconds for the callbacks of the one before it (`DB.afterRollback`, and `afterCommit` in a `refreshDatabase` test), then starts beside them. It waited until they had ended.
- A transaction that such a callback started rolls back with a `StateError` when it has run no query for ten seconds while other work of the transaction around it waits for it to end.
- A query of a transaction no longer waits for the callbacks of a nested one that has ended, only for transactions those callbacks opened.

### Fixed

- A transaction no longer hangs when a callback of a nested one (`DB.afterRollback`, and `afterCommit` in a `refreshDatabase` test) waits for work that was itself waiting for that nested one: a query or a `Cache.remember` of the body, or the next nested transaction. The same holds for a transaction the callback starts without awaiting it. Such calls ended before 1.29.3.
