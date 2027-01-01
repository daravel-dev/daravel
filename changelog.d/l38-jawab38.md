### Fixed

- `dart:io` engine: a streamed answer (`Response.stream`, a file, a download, `withUpstream`) to a request with a body above 256 KB, or a chunked one, that the route did not read was lost: the client got a reset instead. The server now closes its side behind the answer and goes on reading for up to a second, as it did behind an answer held in memory. The same holds for every other answer that goes out before all of its request has come, such as a `400`, a `431` or one to a request with another one behind it.
