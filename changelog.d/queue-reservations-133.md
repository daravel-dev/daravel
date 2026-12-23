### Fixed

- A failed job whose earlier record is in `failed_jobs` still (its worker died before it removed the job) can no longer be lost: the new record takes the place of the earlier one in one transaction. Before, the earlier one was deleted first, and a worker that died just then left the job in neither store when another worker had removed it from the queue meanwhile. The same for a job that Horizon quarantines.
- `redis` queue: a worker that had lost its job, and whose job was then retried from `failed_jobs`, could take the new run for its own when that had as many attempts: it deleted, released or extended the job of the worker that ran it. Every reservation has an identity of its own now, a field `reservation` in the hash of the job. The payload is as it was, and workers of an earlier version may run beside the new ones: they still tell a reservation by its attempts, so they keep this fault until they are replaced. The Horizon master hands back the job of a worker it killed by the same identity: it could take that later run away from its worker.

### Upgrade notes

- New public name: `ReplacingFailedJobProvider`, which `DatabaseFailedJobProvider` and `MemoryFailedJobProvider` implement. With a failed job provider of your own that refuses a second record for a uuid and does not implement it, a job that fails again while its earlier record is still there keeps that record, with the earlier reason, instead of losing it for a moment.
- New public names: `QueuedJob.reservation`, `ReservationReclaimableQueueDriver`, which `RedisQueue` implements, and `Heartbeat.jobReservation` in Horizon. A queue driver of your own needs neither, unless its jobs keep their id when they are queued again.
- A failed job that comes back from a worker that died, and fails without having run again, keeps its reason but gets a new row id in `failed_jobs`. Its uuid stays: `queue:retry` takes either.
