### Added

- `daravel_pulse`: `PULSE_WORK_QUERY_THRESHOLD` (`PulseConfig.workQueryThreshold`): from this many queries on, a job, a scheduled task or a named scope is listed on the card "N+1 and query storms", in place of `PULSE_N_PLUS_ONE_THRESHOLD` and `PULSE_QUERY_STORM_THRESHOLD`, which stay those of requests. Unset, those two count for all. For jobs that ask often by design: they no longer fill the card, and a page that repeats itself still shows.
- `daravel_pulse`: a card says how much it left out. Each isolate keeps at most 50 different slow queries (routes, exceptions, jobs and so on) of ten minutes, the first ones, so that what a worker sends stays small (69 KB for 2,000 different slow queries and routes); those after them vanished without a word. The page counts them now ("1,950 more not listed"), and its API has them by card as `left_out`.

### Changed

- `daravel_pulse`: with `PULSE_STORAGE_DRIVER=database`, one load of the dashboard asks the database 5 queries instead of 12, whatever its range: the entries of every kind come in one statement (a `UNION ALL`, each part with its own limit of 5,000 and read from the index), where the same statement ran eight times, more than the threshold from which Pulse lists others.

### Upgrade notes

- `daravel_pulse`: the *Exceptions* card also lists what jobs throw, once for each attempt, by class and place, as Laravel's worker reports it; before, it listed those of requests only, and a failed job was on the jobs card alone.

### Fixed

- `daravel_pulse`: the dashboard of a server with one isolate shows what its embedded workers (`SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER`, `withEmbeddedWorker`) recorded: their jobs, queries, repeated queries and exceptions, and their isolates on the *Workers* card. They sent it all along, but only a server with more isolates read it.
