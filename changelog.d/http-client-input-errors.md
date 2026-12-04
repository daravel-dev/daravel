### Added

- `ClientDisconnectedException` (an `HttpException`, status 499): what reading a request body throws when the client closes its connection, or the connection fails, before the body has arrived; its `cause` is what `dart:io` reported.

### Changed

- Reading a request body no longer throws the `HttpException` of `dart:io`, wherever the body is read (`request.all()`, `validate()`, `bytes()`, `bodyStream()`, a multipart upload, `UpstreamProxy.forward`). For a client that went away it throws `ClientDisconnectedException` (499); for a chunked body that cannot be parsed (a chunk size that is not hexadecimal, a chunk longer than its size) it throws `BadRequestHttpException` (400, "Malformed request body."). The exception handler, the reporters and the access log see that 499 or 400. Until now they saw an unhandled exception, logged as an error, and a 500; for a multipart upload a 400 ("Unexpected end of multipart body."); in `UpstreamProxy.forward` a 502 with an error log. In both cases the client receives no response, as before: it is gone, or `dart:io` has closed its connection.
- `request.query` and `request.queryMulti` decode the query string as `queryInput` does; for a well-formed query they give what `Uri.queryParameters` and `Uri.queryParametersAll` give.

### Fixed

- A client that disconnects in the middle of its request body is no longer reported as an unhandled exception and logged as an error: the exception handler logs `ClientDisconnectedException` once at info level (without the query string), and a reporter that skips an `HttpException` below 500 skips it too (#561).
- `request.queryInt()`, `integer()` and `input<int>()` give the fallback for `NaN`, `Infinity` and a number that overflows to one (`1e999`), as for any other text that is not a number, instead of answering 500 (#562).
- Bytes that are not UTF-8 in a query string (`?q=%FF`), a form body or a text body are read with U+FFFD in their place, as a multipart field already was, instead of answering 500 (#563); `request.query` and `queryMulti` read them the same way. In a route parameter the segment is kept as it was sent, a multipart `filename*` that is not UTF-8 is left out (the part is then a file under its `filename`, or a field when it has none), and a signed URL with such a query is not valid: none of them answers 500 any more.
- A form body whose value holds a character that is not percent-encoded (`name=café`, as `curl -d` sends it) keeps the pair; it was dropped.

### Upgrade notes

- New public name: `ClientDisconnectedException`. Code that caught the `HttpException` or another `IOException` of `dart:io` around `request.bytes()`, `bodyStream()` or a body parser, and a reporter that looked for it, no longer receive it: for a client that disconnected they receive `ClientDisconnectedException`, with the `dart:io` error as its `cause`; for a chunked body that cannot be parsed they receive `BadRequestHttpException`, without the `dart:io` error.
