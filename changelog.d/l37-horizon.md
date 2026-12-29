### Fixed

- Horizon: a job is no longer failed for the timeout of the job its worker ran before it. A master that was held up judged a worker by a report that was no longer true, killed it, and marked the job it had begun meanwhile (`failOnTimeout`, or the last try) to fail. It now reads every report that has arrived first, and a kill that still hits the next job makes that one available again at once.
- Horizon: a `failOnTimeout` job (or one on its last try) whose worker is killed because `QUEUE_RETRY_AFTER` is near, before its timeout plus `HORIZON_KILL_GRACE`, fails at its next reservation. It ran once more.
- Horizon: a worker that was being started when Horizon stopped is stopped too. It never heard the stop: Horizon waited out `HORIZON_SHUTDOWN_TIMEOUT` for it, and with a very short one the worker went on taking jobs, supervised by nobody.
