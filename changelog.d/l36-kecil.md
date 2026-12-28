### Changed

- `JwksVerifier`: after the provider changed its keys, a token with the new key is refused for about 10 seconds at most once the provider serves that key, no longer for up to a minute, whatever tokens with made-up key names arrive meanwhile (issue #1029).

- `daravel_pulse` without `PULSE_STORAGE_DRIVER=database`: a worker sends the coordinator the ten minutes it recorded in since the last time, not its whole day again, and the dashboard reads those of the period it shows. With a full recorder that is 0.24 MB instead of 34 MB each time, 3 ms of the worker instead of 550. What could not be sent is sent again a few seconds later, also when nothing more is recorded (issue #165).

- `Context` in a queue worker holds after each job what it held when the worker began: what listeners of the job's events (`JobProcessing`, `JobProcessed`, `JobFailed`) added goes with the job, as in Laravel, whose worker resets its scope before each one. `schedule:work` does so each minute for what the conditions of its tasks added. Jobs and scheduled tasks have a context of their own as before (issue #165).

### Upgrade notes

- `Context`: what a listener of a job's events adds in a queue worker no longer stays for the jobs after it, nor in the worker's log entries after the job. Add what describes the whole worker before it begins. Two `QueueWorker`s that an application runs itself share what listeners add when they run in one scope, and the end of a job of the one takes it from the other: give each a scope (`app.run(() => worker.run(…))`), as `queue:work` has.
- `JwksVerifier` can ask the provider for its keys more often: for tokens whose `kid` is not among the keys held, up to 6 times a minute in each isolate and application container, at least 10 seconds after the last fetch, where it was once a minute. The gap is a sixth of `refetchInterval`, but not under 5 seconds unless `refetchInterval` itself is; with `refetchInterval: const Duration(minutes: 6)` it is a minute. While no key is held at all it is 5 seconds, as before.

### Fixed

- `daravel_permission` on SQLite: `AddPermissionTeamFields` makes an existing `roles_global_role_names_unique` again when it names a collation (`name COLLATE BINARY`), so that the index takes two names for one where the column does, `admin` and `Admin` in a `COLLATE NOCASE` column (issue #965).
- `daravel_permission`: `permission:assign` and `permission:revoke` write in the team that `--team` named and the role was looked up in, whatever team the application's own code sets in between (issue #963).
- `daravel_permission`: when an assignment written while `AddPermissionTeamFields` runs stops it at its second check, the message says that earlier changes to the tables stay on MySQL, MariaDB and SQLite and that the next run goes on from there, no longer that nothing was changed. The guide says to keep the application from writing meanwhile (issue #963).
