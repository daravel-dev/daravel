### Upgrade notes

- Breaking: a `DB.transaction` that a listener (`DB.listen`, `DB.listenTransactions`, `Event.listen<TransactionCommitted>`) starts inside another transaction, and that is still open when the body around it returns, now always rolls that body back with a `StateError`. Before, it did not count when the event came from the framework's own work, such as the unique lock of a job or a cache write in the database: the transaction could commit with half of the listener's writes and without its `afterCommit` callbacks. Write from the events of the outermost transaction (`depth` 1), or do not start a transaction in the listener.
- Breaking: a transaction now rolls back when the unique lock of a job dispatched in it cannot be taken (the lock store is down) and nothing awaits the `Queue.dispatch`, also inside `unawaited(...)`. It throws the error of the lock store, as it does when the dispatch is awaited and as Laravel does. Before, the error was only logged and the transaction committed without its job. To commit without the job, handle the error: `Queue.dispatch(job).ignore()` or a `catchError`. A `Queue.push` that nothing awaits is not covered: await it.

### Fixed

- The `StateError` of a transaction rolled back because of a nested `DB.transaction` that late work called after its body had returned (while it still waited for the unique lock of a job, or for a cache write in the database) now says so. It said that the nested one was open when the body returned.
- A `Queue.dispatch` that is the last statement of a transaction and that nothing awaits takes the unique lock of its job before the commit, as every other dispatch in a transaction does. It could take it only after the commit, too late to roll back.
