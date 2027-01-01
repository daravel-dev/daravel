### Changed

- Queue: a worker whose job failed because what it needs is away for now (the database, Redis, and what an application names with `exceptions.unavailable<T>()`) waits before it takes the next job: `--sleep`, and longer for each further one in a row, up to a minute. It took the next job, or the same one again, at once, so while PostgreSQL restarted for a second a worker of the Redis queue used up 20 tries of each job that waited and left them in `failed_jobs`. Laravel's worker ends when a job lost its connection, and its process manager starts it again.

### Upgrade notes

- `queue:work --stop-when-empty` ends after a job that failed because its database, or another store it needs, is away, and leaves the jobs behind it to the next worker, as Laravel's does; it ran through all of them and failed each.
