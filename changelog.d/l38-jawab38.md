### Changed

- `dart:io` engine: a route that stops reading `request.bodyStream()` before its end no longer cancels it at once: what the client still sends is thrown away until the route has answered, then the connection closes. `Request.bodyRefusedWhileReading` is true for such a request too.
- `dart:io` engine, Linux and macOS: an answer to an HTTP/1.0 client without a length (a stream) that fails half way, or is cut off, ends with a reset of the connection. It ended in order, and the client, a proxy among them, took the part for the whole. On Windows, and on the native engine, it still does.

### Fixed

- `dart:io` engine: a streamed answer (`Response.stream`, a file, a download, `withUpstream`) to a request whose body the route did not read was lost when that body was above 256 KB, or a chunked one: the client got a reset instead. The server closes its side behind the answer now and goes on reading for up to a second, on Linux longer while the client goes on taking the answer (until `HTTP_SEND_TIMEOUT` without a byte), as it did behind an answer held in memory. So it does behind every other answer that goes out before all of its request has come, such as a `400` or a `431`. Until then the connection is one of the `open` ones in the line of a stop.
- `dart:io` engine: a streamed answer that failed half way was not logged, and not counted in `ServerEngine.writeFailures`, when the client was still sending a body that nobody read, or when the stream failed with a `SocketException` or a `TlsException`, as the one of an upstream or of a database does. The access log told a `200`. It is a `Failed to write response` now, with the error of the stream.
- A route that read a part of the body and answered (the first bytes of an upload, to refuse it) gave its client no answer at all on the `dart:io` engine: the connection closed first.
- `daravel_test`: with `TestTransport.socket` a request whose connection was reset fails with the reason that the server logged, as one whose answer ended too soon did.
