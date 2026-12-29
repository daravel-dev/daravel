### Upgrade notes

- A job of the `sync` queue with a `retryUntil` that throws, or runs out of time, now fails at once, as in Laravel: `failed_jobs`, `failed()`, `JobFailed`, and `JobExceptionOccurred` with `willRetry: false`. An application that dispatches such jobs on `sync` sees failures it did not hear of before.
- A job that ran out of time stays one when its middleware catches the `TimeoutExceededException`: it fails or is tried again, and the worker ends for a fresh one, where it counted as done. A middleware that wants to drop such a job calls `ctx.delete()`; a `ctx.release(delay)` there no longer counts, the job's `backoff` does.

### Fixed

- A job on the `sync` queue with a retry window (`retryUntil`) that threw was lost: nothing can try it again there, but it was "released", without a record in `failed_jobs` and without `failed()`, its unique lock was kept for up to a year, and `queue:retry` onto `sync` deleted the record of a job that had failed again. It fails now at its first exception, as in Laravel's `SyncQueue::handleException`.
- A middleware that caught a `TimeoutException` around `next()` turned a job that ran out of time into a job that was done: it was removed from the queue with `JobProcessed`, while its handler still ran, and neither `failOnTimeout` nor the restart of the worker took effect.
- A unique job on the `sync` queue that was released (`ctx.release()`, or by `WithoutOverlapping` or a rate limit) kept its unique lock, for up to a year, though it never runs again. The lock is given back.
- A job that had failed, or was to wait for its next try, could be run again by another worker while a slow `JobExceptionOccurred` listener was still at work: the worker let go of its reservation before the listeners, so one slower than `QUEUE_RETRY_AFTER` handed over a job that `ctx.fail()` had ended, and the failure was not recorded. The reservation is kept until the queue knows what became of the job, for as long as the job's `timeout` and a minute at least.
- A worker that slept between the reservation of a job and its start (a suspended machine, a slow `WorkerOptions.onReserved`) ran the job although another worker had it by then: it counted the reservation from the moment it woke. It counts from the reservation itself now, asks the queue when that is long ago, and leaves the job to the other worker.
- The documentation of `Job.debounceId` said that an empty one, the default, means no debounce. It means one group for all dispatches of the class, as in Laravel: only the last of them runs. A job about one record has to name it there.
