### Fixed

- A request that waits for a handler (`HTTP_MAX_CONCURRENCY`) leaves the line when the server ends by `SHUTDOWN_TIMEOUT` or a forced stop. It waited until the handler in front of it ended, and for ever when that never did.
- On an engine other than `dart:io`, a stop whose close failed started the requests in line all the same, after the server had said that it was done and the application had closed its database. None is started any more.
- On an engine other than `dart:io`, a close that fails ends the stop at once, whichever error zone the engine's future is from. Some waited for all of `SHUTDOWN_TIMEOUT` and were reported as timed out.
- A stop asked while an engine other than `dart:io` still binds its port waits a second at most for that to be closed again, and says so when it is not. `start()` waited for ever for one that hangs.
- `ServerEngine.start()` called again while the first call still binds throws the `StateError` it throws for a server that runs. Both bound a port, and a stop closed only the second.
- A callback of the handler limit (`onHandlerLimit`) that throws is logged. It ended a stop with the port still open.
