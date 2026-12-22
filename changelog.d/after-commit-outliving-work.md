### Fixed

- `DB.inTransaction` and `DatabaseManager.inTransactionOn` now return false once the transaction body ends, even while COMMIT is pending. A released savepoint follows its parent.
- Jobs dispatched with `afterCommit` from late work wait for a pending commit or dispatch immediately if it already succeeded. Rollback and timeout discard the jobs and release their unique locks. Late `afterRollback` callbacks start immediately once rollback has finished (#1006).
- Permission cache invalidations now wait for commit even when work resumes after the transaction body ends.
