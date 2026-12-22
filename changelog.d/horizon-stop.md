### Fixed

- `dartisan horizon` ends when a worker was killed for its job's timeout, or crashed, while Horizon stopped or just before. It printed `Horizon stopped.` and then used the database again to make the job available, over a connection that nothing closed: the process stayed until it was killed, on PostgreSQL each time. It now marks the job and makes it available before it stops, within `HORIZON_SHUTDOWN_TIMEOUT` (two seconds at least). When the database takes longer, the job may stay reserved until `retry_after`.
