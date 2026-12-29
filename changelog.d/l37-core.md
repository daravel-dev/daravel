### Upgrade notes

- `/metrics` of a server with one isolate has more in it when embedded workers run beside it: their series are added to the server's own, those by worker isolate under names such as `worker="daravel-queue"`, and the `coordinator_call_*`, `coordinator_state` and `coordinator_bulk_*` metrics of their calls to the coordinator appear.

### Fixed

- `/metrics` of a server with one isolate left out what its embedded workers counted (the queue worker, the scheduler and those of `withEmbeddedWorker`): `queue_jobs_total` stayed empty while the embedded queue worker did its jobs, though the same server with two isolates showed them. They are added there too now. The memory of the process stays one number and no sum.
