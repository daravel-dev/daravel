### Upgrade notes

- Horizon: the status of a Horizon that has not written it for 15 seconds lists no supervisors and no workers. One that stops keeps writing it while its workers finish their jobs; one of 1.36 or before does not, so the `horizon:terminate --wait` of this version, run against it, returns after 15 seconds although a job may still run: use the old binary to stop the old Horizon.

- Horizon: an application that takes longer than a minute to boot in a worker isolate no longer runs under Horizon: the worker is killed and started again.

- Horizon, `HORIZON_STORE=database`: `horizon_snapshots` holds one more row, of `kind` `cursor`, with the id of the last job counted. A dashboard of 1.36 or before that reads the same tables shows that number among the queues of its metrics.

### Fixed

- Horizon: a job is no longer failed for the timeout of the job its worker ran before it. A master that was held up judged a worker by a report that was no longer true, killed it, and marked the job it had begun meanwhile (`failOnTimeout`, or the last try) to fail. It now reads every report that has arrived first, and a kill that still hits the next job makes that one available again at once.
- Horizon: a `failOnTimeout` job (or one on its last try) whose worker is killed because `QUEUE_RETRY_AFTER` is near, before its timeout plus `HORIZON_KILL_GRACE`, fails at its next reservation. It ran once more.
- Horizon: a worker that was being started when Horizon stopped is stopped too. It never heard the stop: Horizon waited out `HORIZON_SHUTDOWN_TIMEOUT` for it, and with a very short one the worker went on taking jobs, supervised by nobody.
- Horizon: a store or a queue that does not answer no longer holds up a stop. The workers were told to stop only after the status was written, so they went on taking jobs, also past `HORIZON_SHUTDOWN_TIMEOUT`; and the job and the database sessions of a worker killed at that deadline were waited for without a limit. The workers are told first now, and the rest gets what is left of the timeout, two seconds at least.
- Horizon: `horizon:terminate --wait` returns once a Horizon that was killed counts as gone (15 seconds after its last status) instead of waiting ten minutes for workers that went with it, and `horizon:list` and the dashboard do not show them any more.
- Horizon: a command sent while a starting Horizon could not read the signal store is obeyed once it can. The first reading that worked took it for one of the time before the start, so a `horizon:terminate`, `horizon:pause` or `horizon:snapshot` that said it was sent did nothing.
- Horizon: workers that cannot build or boot their application are started again after the delay of a crash (one second, two, up to a minute). They were replaced at once, in a loop that kept the CPU busy, and an error of the application factory itself was logged nowhere.
- Horizon: a worker whose application hangs while it boots (it waits for a service that does not answer) is killed after a minute and replaced (`WorkerKilled`, reason `boot`). It kept its place in the pool for ever, and with one worker no job ran any more.
- Horizon: a question to the queue or a store that is never answered is given up after a minute. The auto-scaling of its supervisor waited for that one answer for ever, also when the queue worked again, and so did the reading of `horizon:terminate` and the other commands, and the status.
- Horizon: an `auto` supervisor with `minProcesses: 0` starts a worker whenever jobs wait. When the jobs of the last minute had all taken less than a millisecond, the time they needed counted as nothing, and a pool at zero stayed there, however long the queue.
- Horizon: `dartisan horizon --dashboard=:8090` with a port that is in use stops the workers it had started and ends. It printed the error, and the process stayed, its workers taking jobs with nobody to stop them. A Horizon whose start fails half way (the queue is not reachable) does so too: embedded in a server, each new try added another set of workers beside the ones before.
- Horizon, `HORIZON_STORE=database`: a write that hangs no longer collects memory. The records that wait for it were bounded, but every finished job left one more listener on that write.
- Horizon, `HORIZON_STORE=database`: `horizon:prune` and the trimming of old rows no longer delete a job that was recorded again while they ran, such as an old failure whose retry has just completed.
- Horizon, `HORIZON_STORE=database`: the metric snapshots count every job. One that a worker wrote just after a snapshot, although it had ended just before it (records are written every 250 ms, later while a job blocks the worker), was in neither that snapshot nor the next.
