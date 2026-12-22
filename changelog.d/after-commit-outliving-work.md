### Fixed

- Jobs dispatched with `afterCommit` from work that outlives a transaction now queue once after commit. Rollback and timeout discard the jobs and release their unique locks (#1006).
- Under `refreshDatabase` or `rollbackAfter`, an application's `afterCommit` callback can await a query on the wrapped connection without deadlocking (#1003).
