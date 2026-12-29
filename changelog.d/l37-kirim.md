### Added

- `HTTP_SEND_TIMEOUT` (`ServeOptions.sendTimeout`, 60 seconds, `0` for no limit): on `dart:io` on Linux a client that takes nothing of its answer for that long, while some of it waits, is disconnected, and its request ends: the body is let go, the source of a streamed one cancelled, and its place in `HTTP_MAX_IN_FLIGHT` is free again. It holds for every answer: in one piece, a file, `Response.stream`, `Response.streamJson` and `Response.sse`. It counts from the last byte the client took, so one that reads slowly is not cut, however long the whole takes, nor a stream that has nothing to send, nor a WebSocket, which has limits of its own. Elsewhere the system does not tell how many bytes a client took, and nobody is disconnected for this. The core of the native engine takes `HTTP_NATIVE_SEND_TIMEOUT` first and this one without it. On `dart:io` each one is logged as `Failed to write response` and counted in `http_response_write_failures_total`. `dartisan doctor` warns of `0` in production.

### Upgrade notes

- On `dart:io` on Linux a client that takes nothing of its answer for 60 seconds is disconnected, where the server waited for as long as the client kept the connection open. A client that stops reading on purpose for longer (a download that is paused, a player that has buffered enough) loses its connection and has to ask for the rest, with `Range` for a file: raise `HTTP_SEND_TIMEOUT` for it, or set `0` for no limit.
- `daravel_native`: `CoreTransport.sendTimeout` is a `Duration?`: without one, that of the `ServeOptions` counts.
