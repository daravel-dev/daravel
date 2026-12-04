### Added

- `ClientDisconnectedException` (an `HttpException`, status 499): what reading a request body throws when the client closes its connection, or the connection fails, before the body has arrived; its `cause` is what `dart:io` reported.

### Changed

- A request body cut off by its client is a `ClientDisconnectedException` (499) wherever the body is read: a multipart upload that ended early answered 400 ("Unexpected end of multipart body."), and `UpstreamProxy.forward` answered 502 with an error log when the client, not the upstream, went away.
- `request.query` and `request.queryMulti` decode the query string as `queryInput` does; for a well-formed query they give what `Uri.queryParameters` and `Uri.queryParametersAll` give.

### Fixed

- A client that disconnects in the middle of its request body is no longer reported as an unhandled exception and logged as an error: `request.all()`, `validate()`, `bytes()` and the body stream throw `ClientDisconnectedException`, which the exception handler logs once at info level (without the query string) and which a reporter that skips an `HttpException` below 500 skips too (#561).
- A chunked request body that cannot be parsed (a chunk size that is not hexadecimal, a chunk longer than its size) is a bad request (400) for the exception handler, the reporters and the access log, not an unhandled exception logged as an error with a 500. As before, `dart:io` has closed the connection by then, so the client receives no response.
- `request.queryInt()`, `integer()` and `input<int>()` give the fallback for `NaN`, `Infinity` and a number that overflows to one (`1e999`), as for any other text that is not a number, instead of answering 500 (#562).
- Bytes that are not UTF-8 in a query string (`?q=%FF`), a form body or a text body are read with U+FFFD in their place, as a multipart field already was, instead of answering 500 (#563); `request.query` and `queryMulti` read them the same way. In a route parameter the segment is kept as it was sent, a multipart `filename*` that is not UTF-8 is left out (the part is then a file under its `filename`, or a field when it has none), and a signed URL with such a query is not valid: none of them answers 500 any more.
- A form body whose value holds a character that is not percent-encoded (`name=café`, as `curl -d` sends it) keeps the pair; it was dropped.

### Upgrade notes

- New public name: `ClientDisconnectedException`. Code that caught the `HttpException` or another `IOException` of `dart:io` around `request.bytes()`, `bodyStream()` or a body parser, and a reporter that looked for it to recognise a client that disconnected, now receive `ClientDisconnectedException`, with the `dart:io` error as its `cause`.
