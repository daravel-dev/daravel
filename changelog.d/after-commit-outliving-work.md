### Fixed

- `DB.inTransaction` and `DatabaseManager.inTransactionOn` now return false once the transaction body ends, even while COMMIT is pending. A released savepoint follows its parent.
- Jobs dispatched with `afterCommit` from late work wait for a pending commit or dispatch immediately if it already succeeded. Rollback and timeout discard the jobs and release their unique locks. Late `afterRollback` callbacks start immediately once rollback has finished (#1006).
- Await nested transactions. If a parent commits while a child savepoint is still open, the child's writes stay, its after-commit jobs are dropped, and its rollback callbacks run.
- Rollback callbacks can query the same connection after the level ends. Under `refreshDatabase` or `rollbackAfter`, application after-commit callbacks can also query the wrapped connection without deadlocking (#1003).
- Permission cache invalidations now wait for commit even when work resumes after the transaction body ends.
