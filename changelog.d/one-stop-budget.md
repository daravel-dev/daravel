### Added

- `Supervisor(ownsCoordinator: false)` leaves the coordinator open once the workers are gone, for its creator to close, and `Supervisor(onStopping:)` is called once when a stop begins (a signal, a crash loop, a failed start, a caller).

### Changed

- `Application.serveWith`: the embedded workers (`--embed-queue`, `--embed-scheduler`, `--embed-worker`) are asked to stop as soon as the server starts to stop (a stop signal, a stop the application asks for, the parent of an `APP_PROCESSES` child going away, a supervisor's crash loop), while it answers the requests in flight, within the same `SHUTDOWN_TIMEOUT` (a job that a request dispatches while the server drains may stay in the queue until a worker takes it); in 1.29.0-rc.1 to rc.3 they were asked only once the server had stopped, and got the timeout again. `Application.markDraining` on its own (readiness, and `DrainSignal`, which ends server-sent event streams) leaves them running. Four applications upgraded to rc.3 ran systemd units with `TimeoutStopSec` just above `SHUTDOWN_TIMEOUT`, which killed the workers in the middle of a job.
- `EmbeddedWorkers.stop` keeps to one `timeout` from the call: it asks the running isolates at once and one still being spawned as soon as it runs, kills one whose spawn ends after the timeout before it runs any code (also before the timeout's timer has run), cancels respawns waiting for their delay, and starts nothing once stopped; a role or custom worker listed twice is refused.

### Fixed

- Under a supervisor (`APP_ISOLATES` above 1), `serveWith` closed the coordinator when the HTTP isolates had stopped, while the embedded workers could still need the process cache, rate limits and locks: it now closes it after them, and stops a supervisor still serving first. A server or supervisor that fails to start now shuts the application down, and a child process whose parent is gone asks its embedded workers to stop and waits, within what is left of `SHUTDOWN_TIMEOUT`, for them and for what it holds to be released before it exits.
- `Application.serve` that cannot start (its port is taken) closes what boot opened, as a stop does, before it throws, and one whose `onStarted` throws stops the listener it bound first.
- A stop signal, or a supervisor's stop, that comes while the server is still starting leaves nothing serving (`Application.shutdown()` called during boot is not covered yet): `ServerEngine` closes a port whose bind ends after the stop instead of listening on it, and a `Supervisor` waits for workers still being spawned and kills them before they run (they could listen until their ready timeout). `Application.serve` calls `onStarted` only once the server listens, a supervisor stopped while starting gets no hooks, a rolling restart ends when a stop comes, a worker that fails to boot during a stop no longer holds the stop until its deadline, and a second `EmbeddedWorkers.stop` waits for the first one's stop, within its deadline (only the first caller gets its error).
- An embedded worker whose restart fails to spawn is logged and started again after the crash delay; it was lost until the process restarted.

### Upgrade notes

- A process manager's grace period above `SHUTDOWN_TIMEOUT` now covers the embedded workers as well; twice the timeout is no longer needed. A supervisor (`APP_ISOLATES` or `APP_PROCESSES` above 1) waits two seconds more than `SHUTDOWN_TIMEOUT` before it kills its HTTP workers (the embedded workers get `SHUTDOWN_TIMEOUT`), so leave more than `SHUTDOWN_TIMEOUT` plus two seconds. Upgrading does not change a systemd unit or Compose file you already have.
- `EmbeddedWorkers` copies its `roles` and `custom` lists when it is made, so change them before, and refuses a name listed twice. `Supervisor` has new members `ownsCoordinator` and `onStopping`: an extension member of yours with one of these names is no longer used.
