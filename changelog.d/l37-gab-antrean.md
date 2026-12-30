### Upgrade notes

- A job that calls `ctx.delete()` and then throws is gone, as in Laravel: it is not tried again, and is neither in `failed_jobs` nor told to `failed()` or a `JobFailed` listener. `JobExceptionOccurred` still comes, with `willRetry: false`, and the worker logs the error. A job that should fail there calls `ctx.fail(error)`.

### Fixed

- A job that dropped itself with `ctx.delete()` and then threw (while it cleaned up, or in a middleware around it) ran again, as often as its `tries` allowed, and was recorded as failed after the last one. `ctx.delete()` is the last word now, as it was already for a job that ran out of time.
- A worker whose queue is paused (`queue:pause`, `horizon:pause`, `horizon:pause-supervisor`) no longer waits for jobs of that queue. On Redis a job there that had become due, such as a released or delayed one, ended each wait at once, and every such worker asked Redis again without a pause until the queue went on. It also took the word about a new job from a worker that was not paused, which then found the job only after `--sleep`.
- A job with a `timeout` shorter than a minute could be given to a second worker, and use up its tries without having run, while the first one waited for a slow `JobProcessing` listener: that listener has a minute at least, but the reservation was kept only for the job's `timeout`. With `QUEUE_RETRY_AFTER` under a minute the other worker took the job meanwhile. The reservation is kept for as long as the listener is waited for.
- The notes of the scheduler about the tasks it has begun, now kept for a day, are kept for two minutes in a cache store that ends with the process (`process`, the default, and `memory`), where no later scheduler could read them. With the embedded scheduler seven tasks that run each minute filled the 10 000 places of that store, and pushed out what the application had in it: values without an end, sessions, answers kept for `Idempotency-Key`.
