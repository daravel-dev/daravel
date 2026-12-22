### Changed

- A job of a scheduled `queue:work` that ran past its timeout, with its handler still running, waits at least two minutes for its next try (its backoff when that is longer). The process or isolate that handler runs in has ended by then, so no worker runs the job beside it, in another process either.

### Fixed

- `schedule:work` and `schedule:run` no longer cut the other tasks off when a scheduled `queue:work` releases a job whose handler still runs. They ended at once with exit code 1; now the tasks of the minute under way still run, for up to 30 seconds after it, and then the command ends with 1. No new minute begins and no scheduled worker takes another job meanwhile. When the queue does not take the job back (its store is down), they still end at once.
- The embedded scheduler (`serve --embed-scheduler`) is started again in that case, after the same tasks, and the server serves on. It only logged a warning, and the next try could run beside the first handler.
