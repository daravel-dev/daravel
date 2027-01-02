### Fixed

- `RouteEntry.idempotent()`: while its cache store is away the refused requests are one line a second in the log, with the cause, as every other outage is. Each was an `error` line with a stack trace, hundreds of them in the second that Redis takes to restart. `Retry-After` of that `503` is 1 to 3 seconds, so that the clients do not come back all at once; it was always 1. An error that leaves open whether the store has written something is told as before.
