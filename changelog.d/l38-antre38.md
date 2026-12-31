### Added

- `dartisan queue:work --force`, `force` of Horizon's `SupervisorPlan` and `evenInMaintenanceMode()` on a scheduled task: what works all the same while the application is down, as in Laravel.

### Upgrade notes

- `dartisan down` holds the queue workers and the scheduler too, as Laravel's does; until now only requests were stopped, and jobs and scheduled tasks went on working on the tables that the application was taken down for. A worker (`queue:work`, the embedded one, Horizon's) finishes its job, takes no new one and goes on after `dartisan up`; it does not end, but `queue:work --stop-when-empty` and `--once` do, without a job. A scheduled task that is due is skipped with the reason `maintenance` and not made up for. Have the old way with `queue:work --force`, `force: true` in a Horizon `SupervisorPlan` and `evenInMaintenanceMode()` on a task; a scheduled `up` needs the last. An embedded worker has no such setting: run `queue:work --force` beside the server instead. New public names: `WorkerOptions.force`, `SupervisorPlan.force`, `HorizonWorkerStart.force`, `ScheduledTask.evenInMaintenanceMode`, `ScheduledTask.runsInMaintenanceMode`, and `isDownForMaintenance` of `QueueManager` and `Scheduler`, for one that you make yourself: without it nothing is held.
- New public name: `ClearedLocksQueueDriver`, for a queue driver of your own whose `clear` can tell of the unique jobs that it deleted, so that their locks are given back.

### Fixed

- The `memory` and `process` cache stores and the JWT denylist, once full, dropped the least recently used entry although expired ones were still there: they looked for those once per sixteenth of their limit only. A stored answer of an idempotent route could go before its time, and a revoked token was accepted again. An entry that is still good now goes only when none has expired.
- A put into a full `memory` or `process` cache store took longer the more entries the store holds: about 30 microseconds with 100,000, where one below the limit takes less than one. It takes between one and two now. The order in which entries go is the same.
- A job that called `ctx.release(delay)` and then threw, or ran out of time, was tried again after its backoff, at once without one, and not after that delay. As in Laravel, its own delay stands. It waits longer only when its handler still runs after the time limit, until the worker's process has had its time to end, and when its lock store failed, for that. On its last try it fails, as before.
- `daravel_redis`: `queue:clear` and `horizon:clear` left the unique locks of the jobs they deleted, those pushed while a long queue was cleared among them: every dispatch of those ids was skipped until `uniqueFor` ended, by default a year later. As on the `database` queue, the lock of each job that waited is given back, and that of a job a worker has stays until it is done. Laravel leaves them all.
