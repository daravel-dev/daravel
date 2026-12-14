### Added

- `AttemptReclaimableQueueDriver` in `package:daravel`, a `ReclaimableQueueDriver` with `reclaimReservation(queue, jobId, attempts: n)`: it makes a reserved job available again only while the job's `attempts` are still `n`, the reservation the gone worker held, and returns false otherwise. `MemoryQueue`, `DatabaseQueue` (`AND attempts = ?` in the same `UPDATE`) and daravel_redis `RedisQueue` (the same Lua script, list and stream engines, comparing the job hash's `attempts` first) implement it. (#746)

### Fixed

- When the Horizon master handed back the job of a worker it killed or that went down, the queue matched the job by id only: a job that had left that worker just before (released, or failed with tries left) and that another worker had reserved since was taken from that worker, and a third worker could run it beside the second. The master now hands the job back with the attempt the worker last reported, through `reclaimReservation` when the connection's driver has it, so such a job stays with the worker that holds it; the master logs `Job UUID of NAME was no longer its reservation.` A driver that implements only `ReclaimableQueueDriver`, or a report without an attempt, is still reclaimed by id. (#746)

### Upgrade notes

- On the memory, database and Redis queues the Horizon master no longer hands back a job another worker reserved after the killed worker's last report; where it did before, that job now stays reserved by the other worker. `HorizonMaster`'s info line for a job it did not hand back, and the end of its warning for a job killed past its timeout that it did not hand back, now read `was no longer its reservation` instead of `was no longer reserved`. (#746)
- New public names in `package:daravel`: `AttemptReclaimableQueueDriver` and its `reclaimReservation`, also a new member of `MemoryQueue`, `DatabaseQueue` and daravel_redis `RedisQueue`. An application that declares its own `AttemptReclaimableQueueDriver` and imports `package:daravel` unprefixed would see the names clash. (#746)
