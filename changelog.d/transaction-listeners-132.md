### Fixed

- A listener of `TransactionBeginning`, `TransactionCommitted` or `TransactionRolledBack` that fails is logged as a warning. It ended as an unhandled error.
- `DB.listenTransactions`: a callback that throws at the beginning of a nested transaction rolls its savepoint back, one that throws at the end of a nested transaction leaves the outer transaction usable, and one that throws after a rollback no longer replaces the error of the transaction (it is logged).
