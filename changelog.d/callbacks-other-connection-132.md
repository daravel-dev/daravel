### Upgrade notes

- Breaking: work that waits for a transaction now also waits for one on a named connection (`DB.transaction(..., connection: 'legacy')`), as in Laravel: jobs, broadcasts, `Event.dispatchAfterCommit` and `DB.afterCommit` start once it commits, and a rollback drops them. Until now they started at once there. A `Queue.dispatch` awaited in such a transaction therefore gives `null` instead of a job id, as on the default connection. To push at once, use `Queue.dispatch(job).beforeCommit()`, or `afterCommit: false` for a broadcast.

### Fixed

- `DB.afterRollback` in a transaction on a named connection runs its callback when that transaction rolls back; it was silently dropped. A unique job dispatched there gives its lock back at a rollback.
