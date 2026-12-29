### Upgrade notes

- `/metrics` of a server with one isolate has more in it when embedded workers run beside it: their series are added to the server's own, those by worker isolate under names such as `worker="daravel-queue"`, and the `coordinator_call_*`, `coordinator_state` and `coordinator_bulk_*` metrics of their calls to the coordinator appear.

### Fixed

- `/metrics` of a server with one isolate left out what its embedded workers counted (the queue worker, the scheduler and those of `withEmbeddedWorker`): `queue_jobs_total` stayed empty while the embedded queue worker did its jobs, though the same server with two isolates showed them. They are added there too now. The memory of the process stays one number and no sum.
- `daravel_native`: pushes to WebSocket clients held the isolate, up to a millisecond each time, for an answer that nobody owes. The core counted every write to a WebSocket as a question, until that client said something of its own, and waited inside the turn as it does for the reply of a database: with 200 clients and 2,000 pushes a second that was about half of the time, while messages of other isolates and timers waited. What is sent to a WebSocket counts for nothing there now, and a turn that only pushes does not wait either while a statement is outstanding. A message of another isolate waits 0.13 to 0.15 ms at p95 instead of 0.83 to 0.90. A single client that answers each message at once had profited from the wait: its echo is as fast as on `dart:io` now, about a sixth slower than in 1.36.0.
