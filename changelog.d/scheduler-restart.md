### Changed

- A job of a scheduled `queue:work` that ran past its timeout, with its handler still running, waits at least two minutes for its next try (its backoff when that is longer). The process or isolate that handler runs in has ended by then, so no worker runs the job beside it, in another process either. The wait counts towards the job's `retryUntil`: when that passes meanwhile, the job fails with `MaxAttemptsExceededException` without another try, so leave more than two minutes after the timeout, or use `tries`.

### Fixed

- `schedule:work` and `schedule:run` no longer cut the other tasks off when a scheduled `queue:work` releases a job whose handler still runs. They ended at once with exit code 1; now the tasks of the minute under way still run, for up to 30 seconds after it, and then the command ends with 1. No new minute begins and no scheduled worker takes another job meanwhile.
- The embedded scheduler (`serve --embed-scheduler`) is started again when a scheduled `queue:work` releases a job whose handler still runs, after the same tasks, and the server serves on. It only logged a warning, and the next try could run beside the first handler.
- When the queue does not take back a job of a scheduled `queue:work` whose handler still runs, or cannot fail or remove it (its store is down), `schedule:work` and `schedule:run` still end at once, and the embedded scheduler is now started again at once: tasks under way are cut off, and tasks of that minute can run a second time when `CACHE_STORE` lives in the process.
