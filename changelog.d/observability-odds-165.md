### Added

- `CompressResponseMiddleware(offloadAbove:)`: a body of 1 MiB or more is gzipped on a worker isolate of `Concurrency`, so the other requests of the isolate do not wait for it (about 6 ms per MB at level 6); a smaller one stays on the event loop, and so does every body with `offloadAbove: null`. When the pool cannot run the task (refused under a bounded `Concurrency.maxQueue`, shut down, or a worker lost), the body is compressed on the event loop as before instead of failing the response; with the default, unbounded queue a large body waits for a free worker (#165).

### Fixed

- `/up/ready`: a readiness check that passed its timeout went on running (a `SELECT 1` on a database that does not answer holds its pool connection until the database's own timeout), and the next probe started another, so a hung database took one more connection of each worker every second. A check that timed out is now not started again until that run ends: it fails with "still running" meanwhile. A run that has not ended after `HealthChecker.abandonAfter` (30 timeouts, at least a minute) is given up on, so a check that never ends is started again then instead of failing readiness until the server restarts. `Application.healthChecker` is one checker for the application's life instead of a new one on each read (#165).

### Upgrade notes

- `CompressResponseMiddleware` gzips bodies of 1 MiB or more on a worker isolate, through the `Concurrency` pool, which it starts on first use when nothing else has. Each isolate's pool spawns up to `Concurrency.maxWorkers` workers, so with `serve --isolates=N` compression can run N times that many, each with its own memory. Pass `offloadAbove: null` to keep every body on the event loop, as before.
- Under `Concurrency.fake`, a response of 1 MiB or more through `CompressResponseMiddleware` now counts one task in `fake.ran`, so an existing `assertRanCount` around such a response may need one more.
