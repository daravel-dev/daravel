### Added

- `daravel_pulse`: the card "N+1 and query storms" lists every unit of work, not only requests: a job (`JOB`, by the name that slow jobs have, each attempt, also a failed one and one of the `sync` driver), a scheduled task (`TASK`, a scheduled command included) and a scope that the application names (`SCOPE`: `app.run(…, scope: 'poll')`, `Container.runScoped('poll', …)`), with the same `PULSE_N_PLUS_ONE_THRESHOLD` and `PULSE_QUERY_STORM_THRESHOLD`. Give each turn of a command that loops a scope with a name, and its repeated queries show up (on the dashboard of the server with `PULSE_STORAGE_DRIVER=database`, for a command is a process of its own). A command itself, a queue worker, the scheduler and a scope open for more than an hour are not listed (the queries of such a scope count for the unit around it). Requests and other work have ten places each on the card, and groups of their own in the recorder and the storage.

### Changed

- `daravel_pulse`: a request, a job, a task or a scope counts at most 512 different statements apart; those after them count in its total only. An application that writes values into its SQL made a new entry for each query of a request.

### Upgrade notes

- `daravel_pulse`: the queries of a `sync` job or a named scope that is past a threshold are listed for it, and no longer count for the request that ran it; those of one below the thresholds count for the request, as before, but not those of the small jobs that a queue worker runs inside a request (a route that drains the queue), nor what the worker itself asks its queue. `query_storms` in the API of the dashboard has rows with `JOB`, `TASK` or `SCOPE` as their `method`, and up to 20 rows instead of 10. With `PULSE_STORAGE_DRIVER=database`, the rows of jobs, tasks and scopes have the kind `work_storms` in `daravel_pulse_entries` (no migration): a server of 1.36 on the same tables leaves them out, and goes on with the rows of requests.
