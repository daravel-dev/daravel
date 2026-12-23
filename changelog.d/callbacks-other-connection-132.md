### Upgrade notes

- Breaking: work that waits for a transaction now also waits for one on a named connection (`DB.transaction(..., connection: 'legacy')`), as in Laravel: jobs, broadcasts, `Event.dispatchAfterCommit` and `DB.afterCommit` start once it commits, and a rollback drops them. Until now they started at once there. A `Queue.dispatch` awaited in such a transaction therefore gives `null` instead of a job id, as on the default connection. To push at once, use `Queue.dispatch(job).beforeCommit()`, or `afterCommit: false` for a broadcast. The transaction that counts is the innermost, as in Laravel: dispatched in a transaction on `legacy` that is itself inside one on the default connection, a job is now pushed when the one on `legacy` commits, and may find rows of the outer one not committed yet. Dispatch it in the outer body when it needs those. With the `database` queue that push is part of the outer transaction, when that is on the connection of the queue: workers see the job once the outer one commits, and its rollback takes the job away, though the one on `legacy` has committed.

### Fixed

- `DB.afterRollback` in a transaction on a named connection runs its callback when that transaction rolls back; it was silently dropped. A unique job dispatched there gives its lock back at a rollback.
