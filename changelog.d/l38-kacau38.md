### Changed

- Queue: a worker whose job failed because what it needs is away for now (the database, Redis, and what an application names with `exceptions.unavailable<T>()`) waits before it takes the next job: `--sleep`, and longer for each further one in a row, up to a minute. It took the next job, or the same one again, at once, so while PostgreSQL restarted for a second a worker of the Redis queue used up 20 tries of each job that waited and left them in `failed_jobs`. Laravel's worker ends when a job lost its connection, and its process manager starts it again.

### Fixed

- A queue worker that is told to end while it waits, by `queue:restart` or because its `--max-time` is over, ends after that wait, as Laravel's does. It took one job more first: after a deploy that may be one which only the next release knows, and it was put into `failed_jobs`.
- Logs: a program that writes its log to stdout or stderr goes on when whoever read them is gone: the supervisor of `APP_PROCESSES` that was killed, or a log shipper behind a pipe. The second line after that ended the isolate with `FileSystemException: File closed`, so server processes whose supervisor died cut the requests they were to finish, and had their database sessions ended. The lines are lost, and counted in `log_lines_dropped_total`. The supervisor, which hands on what its processes write, goes on as well.

### Upgrade notes

- `queue:work --stop-when-empty` ends after a job that failed because its database, or another store it needs, is away, and leaves the jobs behind it to the next worker, as Laravel's does; it ran through all of them and failed each.
