### Fixed

- A stop with `force` closes every WebSocket at once with `1001`, also those of a route with a drain spread (`REVERB_DRAIN_SPREAD`), and also when it ends an earlier stop that still waited. Those stayed open for a random time within the spread. A WebSocket that ends before its moment leaves no timer behind any more, which kept the isolate alive until then.
- A request that waits for a handler (`HTTP_MAX_CONCURRENCY`) leaves the line when the server ends by `SHUTDOWN_TIMEOUT` or a forced stop. It waited until the handler in front of it ended, and for ever when that never did.
- On an engine other than `dart:io`, a stop whose close failed started the requests in line all the same, after the server had said that it was done and the application had closed its database. None is started any more.
- On an engine other than `dart:io`, a close that fails ends the stop at once when its future belongs to the zone in which the engine was bound, also when the stop is asked in another error zone. Such a stop waited for all of `SHUTDOWN_TIMEOUT` and was reported as timed out. A future of any other error zone that fails is not heard of before that time is over.
- A stop asked while an engine other than `dart:io` still binds its port waits a second at most for that to be closed again, and says so when it is not. `start()` waited for ever for one that hangs.
- On an engine other than `dart:io`, a close that fails with a `TimeoutException` of its own is logged as a failed close. The stop was reported as if `SHUTDOWN_TIMEOUT` had been over.
- `ServerEngine.start()` called again while the first call still binds throws the `StateError` it throws for a server that runs. Both bound a port, and a stop closed only the second.
- A callback of the handler limit (`onHandlerLimit`) that throws is logged. It ended a stop with the port still open.
- The answer to an upload that was not read says `Connection: close` when it is streamed too. The connection was closed behind it without a word.
- With `HTTP_MAX_CONCURRENCY=auto` and one busy pool that has a queue, a handler that waited for a quiet pool and worked a moment later is counted once; with two such busy pools it may still count twice. It always did, so the limit stayed up to twice as high as meant.
- A request that asks for an upgrade to anything but a WebSocket, in a `Connection` line with more than 256 bytes to take out (spaces, or the word again and again), and that has a body is answered `400`. It was handled as if it had no body.
- A request that asks for an upgrade to a protocol whose name only contains `websocket` (`websocket-v2`, `websocket/13`) is served with its body, as one that asks for any other upgrade the server does not know. It was handled as if it had no body.
- A `ServerTransport` is given no body in any answer to a `HEAD`. One held in memory came with its bytes, also when the server answered itself (`503`, `431`, `400`); both engines of `daravel_native` left them out by themselves.
- An answer of the server itself (`503`, `431`, `400`) that a `ServerTransport` cannot write ends its connection (`ServerTransportExchange.abort`), as any other does.
- A `ServerTransportExchange.abort` that throws after a failed answer is no uncaught error any more.

### Upgrade notes

- `ServerEngine.stop(force: true)` no longer spreads the close of WebSockets: all clients of a server that is stopped so may connect elsewhere at the same moment. A stop without `force` spreads it as before.
- A `ServerTransport` of your own: `ServerTransportResponse.bytes` is empty in every answer to a `HEAD`, and `contentLength` is the length to declare. One that counted the bytes for that declares 0 now.
- A client or proxy that asks for an upgrade to anything but a WebSocket on a request with a body gets a `400` when its `Connection` line has more than 256 bytes to take out (spaces, or the word again and again). No known one writes such a line; before, its body was left out without a word.
