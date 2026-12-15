### Fixed

- Graceful shutdown waits for the requests in flight, as the guide says it does. `ServerEngine.stop` ended, and `Application.serve` released the database and the other resources, as soon as the listener was closed, 250 ms (`drainGrace`) after the signal, while requests were still being handled; `SHUTDOWN_TIMEOUT` was never reached, because `HttpServer.close` does not wait for the connections whose requests are in progress. The server now waits until every request in flight has been answered and its `terminate()` has run, up to `SHUTDOWN_TIMEOUT`, then logs `Shutdown timeout reached` and closes the connections that are left.

### Changed

- A drain lasts as long as the slowest request in flight, up to `SHUTDOWN_TIMEOUT` (30 s by default), where it used to end after `drainGrace` whatever was in flight: keep the orchestrator's grace period above `SHUTDOWN_TIMEOUT`, as the Deployment guide says. `ServerEngine.stop(force: true)` asked while a drain waits ends the wait. A request that itself asks for the stop (a route that calls `Application.restart`) still gets its answer: inside a request the future of `stop` ends once the listener is closed, and `ServerEngine.done` waits for that request as for the others. A step of the stop that fails is logged, and `done` completes all the same.
