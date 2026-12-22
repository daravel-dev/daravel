### Added

- `RedisManager.refuseConnections(reason)`, as `DatabaseManager` has it: every later request for a connection that is not there yet throws a `StateError` with the reason.

### Fixed

- Work that outlives the application, such as a job past its timeout or a future nobody waited for, no longer opens a database or Redis connection after `Application.shutdown()`. Nothing closed that connection, and its socket kept the process alive. The work now gets a `StateError`: "the application has shut down". `DatabaseManager.closeAll()` and `RedisManager.close()` on their own still leave the manager usable.
- A log handler that writes to the database when it closes, which is after the application's connections are closed, no longer leaves the connection it opens for that behind: it is closed once the log is.
- A log handler whose `close()` never ends no longer holds `Application.shutdown()`: it has `SHUTDOWN_TIMEOUT` (30 seconds by default), and `shutdown()` then throws a `TimeoutException`, unless something failed before.

### Upgrade notes

- Breaking: code that uses `DB`, a model, `Redis` or another user of a connection after `app.shutdown()` gets a `StateError`, where a new connection opened before. In a test, do the last queries before the shutdown. A `withShutdown` hook with `ShutdownPhase.close` that is added before `withRedis()` runs after Redis is closed, so it gets the error too: a hook that writes to Redis belongs in the default phase, `ShutdownPhase.flush`. So does a log handler that writes to Redis only when it closes: write its lines out in such a hook.
- A log handler that needs longer than `SHUTDOWN_TIMEOUT` to close is now left behind, and `Application.shutdown()` throws a `TimeoutException`. Raise the timeout, or have the handler limit its own wait below it.
