### Fixed

- `DARAVEL_ENGINE=native`: a streamed answer whose stream was read before (a middleware that inspects answers with `response.bodyBytes()` and passes them on) closes the connection and is logged as a failed write, as with `dart:io`. The request waited until the client went.
