### Added

- `CompressResponseMiddleware(offloadAbove:)`: a body of 1 MiB or more is gzipped on a worker isolate of `Concurrency`, so the other requests of the isolate do not wait for it (about 6 ms per MB at level 6); a smaller one stays on the event loop, and so does every body with `offloadAbove: null`. When the pool refuses the task (`Concurrency.maxQueue`), the body is compressed on the event loop as before (#165).

### Fixed

- `/up/ready`: a readiness check that passed its timeout went on running (a `SELECT 1` on a database that does not answer holds its pool connection until the database's own timeout), and the next probe started another, so a hung database took one more connection of each worker every second. A check that timed out is now not started again until that run ends: it fails with "still running" meanwhile. `Application.healthChecker` is one checker for the application's life instead of a new one on each read (#165).

### Upgrade notes

- `CompressResponseMiddleware` gzips bodies of 1 MiB or more on a worker isolate, through the `Concurrency` pool, which it starts on first use when nothing else has. Pass `offloadAbove: null` to keep every body on the event loop, as before.
