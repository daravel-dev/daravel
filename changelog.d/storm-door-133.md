### Upgrade notes

- Load shedding refuses sooner in a storm, and other requests than before. Behind a limit on handlers (`HTTP_MAX_CONCURRENCY`, a number or the default `auto`) a request is let in or refused by the line it finds itself: how many wait before it, at the pace of the last turns. This begins when the line has grown for two windows of 50 ms in a row and one more request would wait longer than `HTTP_MAX_QUEUE_DELAY` (500 ms in production). A burst that arrives within 50 ms, and a fixed number of clients, are answered as before; a load that keeps growing the line gets its `503` within a second where it got it after several, and with `auto` it is refused where it was not. In such a storm a request that has waited twice the limit for its turn is refused too, before its handler runs; until now whoever was in line stayed there. `http_requests_shed_total` rises accordingly, `ServerEngine.queueDelay` counts what a new request would wait in that line, and the warning says `one more request would wait …ms for a handler, behind … others`. Nothing changes with `HTTP_MAX_QUEUE_DELAY=0`, or outside production where it is not set.
- With `HTTP_MAX_QUEUE_DELAY` in effect, a database pool that gives nobody a connection for that long and 200 ms more (a frozen database, or one so slow that every connection is held) refuses a request as it asks for its first connection: a `PoolExhaustedException` and `503` with `Retry-After`, where the request waited for `DB_CONNECT_TIMEOUT` (10 s). Code that catches that exception sees it sooner, with `database` as the name of the connection. These answers count as errors in `http_requests_total`, as after the timeout, and not in `http_requests_shed_total`. Requests that already had a connection are not refused, nor is anybody because of one request that holds more than half of the pool (a report), nor with a pool of one connection.
- A database driver of your own that reports its waits (`ConnectionWaits`): `begin` can throw a `PoolExhaustedException` now. Call it before the pool is asked for a connection, so that nothing is left waiting.
- On `dart:io`, the `503` of load shedding has a `Content-Length` and is no longer sent in chunks, and a request with a body that arrived whole keeps its connection after it.
- New name in `package:daravel/daravel.dart`: `ServeOptions.listenBacklog` (4096), the connections a server lets wait in the kernel. `dart:io` asked for 128 and the native engine for 128 (`relic`) or 1024 (`core`). Linux caps it at `net.core.somaxconn`, which is 4096 since Linux 5.4.

### Changed

- `dart:io`: each worker accepts up to 64 new connections in a turn of its event loop, 16 before, so that in a storm a refusal reaches the clients that waited in the kernel until they timed out.
- `dart:io`: a request that arrives whole while the worker is overloaded is refused before `dart:io` reads it, which costs a fraction of the processor time.
- After the event loop was behind, a worker stops refusing in the turn in which it has caught up, not a few turns later.

### Fixed

- `dart:io`: under load, a request of more than one packet (an upload, as a rule) could have its connection reset without an answer, before the server ever saw it. With its queue of 128 connections full, Linux let new ones in by SYN cookies, which it accepts only with the first packet of a request.
