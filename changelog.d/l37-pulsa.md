### Upgrade notes

- `daravel_pulse`: the *Exceptions* card also lists what jobs throw, once for each attempt, by class and place, as Laravel's worker reports it; before, it listed those of requests only, and a failed job was on the jobs card alone.

### Fixed

- `daravel_pulse`: the dashboard of a server with one isolate shows what its embedded workers (`SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER`, `withEmbeddedWorker`) recorded: their jobs, queries, repeated queries and exceptions, and their isolates on the *Workers* card. They sent it all along, but only a server with more isolates read it.
