### Upgrade notes

- A job that calls `ctx.delete()` and then throws is gone, as in Laravel: it is not tried again, and is neither in `failed_jobs` nor told to `failed()` or a `JobFailed` listener. `JobExceptionOccurred` still comes, with `willRetry: false`, and the worker logs the error. A job that should fail there calls `ctx.fail(error)`.

### Fixed

- A job that dropped itself with `ctx.delete()` and then threw (while it cleaned up, or in a middleware around it) ran again, as often as its `tries` allowed, and was recorded as failed after the last one. `ctx.delete()` is the last word now, as it was already for a job that ran out of time.
- A worker whose queue is paused (`queue:pause`, `horizon:pause`, `horizon:pause-supervisor`) no longer waits for jobs of that queue. On Redis a job there that had become due, such as a released or delayed one, ended each wait at once, and every such worker asked Redis again without a pause until the queue went on. It also took the word about a new job from a worker that was not paused, which then found the job only after `--sleep`.
