### Added

- `dartisan queue:work --force`, `force` of Horizon's `SupervisorPlan` and `evenInMaintenanceMode()` on a scheduled task: what works all the same while the application is down, as in Laravel.

### Upgrade notes

- `dartisan down` holds the queue workers and the scheduler too, as Laravel's does; until now only requests were stopped, and jobs and scheduled tasks went on working on the tables that the application was taken down for. A worker (`queue:work`, the embedded one, Horizon's) finishes its job, takes no new one and goes on after `dartisan up`; it does not end, but `queue:work --stop-when-empty` and `--once` do, without a job. A scheduled task that is due is skipped with the reason `maintenance` and not made up for. Have the old way with `queue:work --force`, `force: true` in a Horizon `SupervisorPlan` and `evenInMaintenanceMode()` on a task; a scheduled `up` needs the last. An embedded worker has no such setting: run `queue:work --force` beside the server instead. New public names: `WorkerOptions.force`, `SupervisorPlan.force`, `HorizonWorkerStart.force`, `ScheduledTask.evenInMaintenanceMode`, `ScheduledTask.runsInMaintenanceMode`, and `isDownForMaintenance` of `QueueManager` and `Scheduler`, for one that you make yourself: without it nothing is held.
