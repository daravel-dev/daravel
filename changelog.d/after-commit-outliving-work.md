### Fixed

- `DB.inTransaction` and `DatabaseManager.inTransactionOn` now return false once the transaction body ends, even while COMMIT is pending. A released savepoint follows its parent.
- Jobs dispatched with `afterCommit` from late work wait for a pending commit or dispatch immediately if it already succeeded. Rollback and timeout discard the jobs and release their unique locks. Late `afterRollback` callbacks start immediately once rollback has finished (#1006).
- Rollback callbacks can query the same connection after the level ends. Under `refreshDatabase` or `rollbackAfter`, application after-commit callbacks can also query the wrapped connection without deadlocking (#1003).
- Permission cache invalidations now wait for commit even when work resumes after the transaction body ends.
