### Fixed

- Two retries of one failed job at once (a double click, the dashboard beside `queue:retry`) push it once; the other answers as for a job that is not there (`QueueManager.retryFailed` null, 404 in Horizon). Before, both pushed it and it ran twice. On Redis the second push also set the job's `attempts` back while a worker ran it, so that two workers held the same reservation. With `failed_jobs` in the database, the record goes in the transaction that pushes the job, so it is there again when the push fails or the process dies; for the `sync` queue, a second SQLite connection and a failed job provider of your own, a lock in the store of `QUEUE_SIGNAL_STORE` keeps the second retry away, as far as that store reaches.
- `redis` queue: a retry of a failed job that its worker has not removed from the queue yet, or that a retry cut off before put there, no longer queues it a second time. One that waits for its first attempt is left as it is. For one that was attempted, the record stays in `failed_jobs` and the retry says that the job is still in the queue: retry it again once it has left.

### Upgrade notes

- New public name: `JobStillQueuedException`, thrown by `QueueManager.retryFailed` (and by `RedisQueue.push` for a payload whose uuid is in the queue) in that case. `retryAllFailed` lists such a job under `skipped`, Horizon's `POST /jobs/retry/{uuid}` answers 409, and `queue:retry` prints it and ends with 1.
