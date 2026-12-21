### Fixed

- A rolling restart (`Supervisor.rollingRestart`, `reverb:restart`, `WorkersRestarted`) no longer reports a worker as `failed` and stops the round when the old isolate's drain fails, for example when a shutdown hook throws. The old isolate reported `WorkerFailed` before it exited, which was counted as its replacement failing to start, even though the replacement came up and served. Its failure is now logged as a warning and the round goes on. A failure that an earlier isolate of a worker reports after its replacement was spawned no longer fails the replacement either.

### Added

- `WorkerFailed.generation` says which spawn of the worker failed, and `Supervisor.debugMessage` (for tests) handles a message as if a worker had sent it.
