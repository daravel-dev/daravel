### Added

- `ServeOptions.fromEnv` takes `handleSignals` (`true` by default), for a server that a command starts beside its own work and that keeps the limits `serve` reads from the environment (#807).

### Upgrade notes

- The dashboard server of `dartisan horizon --dashboard` now takes its request limits and timeouts from the environment, with the defaults of `serve`: it runs its handlers with `HTTP_MAX_CONCURRENCY=auto` in every environment and, under `APP_ENV=production`, sheds load past a 500 ms queue delay (`HTTP_MAX_QUEUE_DELAY`), unless the environment says otherwise (its queue delay counts event-loop lag and the line `HTTP_MAX_CONCURRENCY` keeps; the waits for a pooled database connection that queries measure are reported only to the `serve` server), and a value `serve` refuses (a negative `HTTP_MAX_HEADERS`, say) stops the command before its supervisors start (#807).

### Fixed

- The dashboard server of `dartisan horizon --dashboard` ignored `HTTP_MAX_HEADER_BYTES`, `HTTP_MAX_HEADER_LINE_BYTES`, `HTTP_MAX_HEADERS`, `HTTP_MAX_BODY`, `HTTP_MAX_IN_FLIGHT`, `HTTP_MAX_QUEUE_DELAY`, `HTTP_MAX_CONCURRENCY`, `HTTP_REQUEST_TIMEOUT`, `HTTP_IDLE_TIMEOUT`, `SHUTDOWN_TIMEOUT` and `HTTP_ACCESS_LOG`, and ran with the built-in defaults whatever the environment said; it now applies them, keeping its own host, port and signal handling (#807).
