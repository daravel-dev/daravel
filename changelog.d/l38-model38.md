### Fixed

- A stop on `dart:io` no longer cuts off requests that came on open connections after it had begun, when there were more of them than it had time for. It served them until `SHUTDOWN_TIMEOUT` was over, and the others saw their connection close without an answer. Those that still wait when half of the time that is left after `ServeOptions.drainGrace` has gone by get a `503` with `Retry-After` now, as on the native engine.
