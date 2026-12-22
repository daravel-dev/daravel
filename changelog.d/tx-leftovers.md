### Upgrade notes

- Breaking: a `DB.transaction` that a listener (`DB.listen`, `DB.listenTransactions`, `Event.listen<TransactionCommitted>`) starts inside another transaction, and that is still open when the body around it returns, now always rolls that body back with a `StateError`. Before, it did not count when the event came from the framework's own work, such as the unique lock of a job or a cache write in the database: the transaction could commit with half of the listener's writes and without its `afterCommit` callbacks. Write from the events of the outermost transaction (`depth` 1), or do not start a transaction in the listener.

### Fixed

- The `StateError` of a transaction rolled back because of a nested `DB.transaction` that late work called after its body had returned (while it still waited for the unique lock of a job, or for a cache write in the database) now says so. It said that the nested one was open when the body returned.
