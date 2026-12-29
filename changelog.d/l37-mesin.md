### Fixed

- On an engine other than `dart:io`, a close that fails ends the stop at once, whichever error zone the engine's future is from. Some waited for all of `SHUTDOWN_TIMEOUT` and were reported as timed out.
- A stop asked while an engine other than `dart:io` still binds its port waits a second at most for that to be closed again, and says so when it is not. `start()` waited for ever for one that hangs.
- A callback of the handler limit (`onHandlerLimit`) that throws is logged. It ended a stop with the port still open.
