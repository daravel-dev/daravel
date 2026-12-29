### Upgrade notes

- A job of the `sync` queue with a `retryUntil` that throws, or runs out of time, now fails at once, as in Laravel: `failed_jobs`, `failed()`, `JobFailed`, and `JobExceptionOccurred` with `willRetry: false`. An application that dispatches such jobs on `sync` sees failures it did not hear of before.

### Fixed

- A job on the `sync` queue with a retry window (`retryUntil`) that threw was lost: nothing can try it again there, but it was "released", without a record in `failed_jobs` and without `failed()`, its unique lock was kept for up to a year, and `queue:retry` onto `sync` deleted the record of a job that had failed again. It fails now at its first exception, as in Laravel's `SyncQueue::handleException`.
