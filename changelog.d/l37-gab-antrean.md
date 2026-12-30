### Upgrade notes

- A job that calls `ctx.delete()` and then throws is gone, as in Laravel: it is not tried again, and is neither in `failed_jobs` nor told to `failed()` or a `JobFailed` listener. `JobExceptionOccurred` still comes, with `willRetry: false`, and the worker logs the error. A job that should fail there calls `ctx.fail(error)`.

### Fixed

- A job that dropped itself with `ctx.delete()` and then threw (while it cleaned up, or in a middleware around it) ran again, as often as its `tries` allowed, and was recorded as failed after the last one. `ctx.delete()` is the last word now, as it was already for a job that ran out of time.
