### Added

- `ClientDisconnectedException` (an `HttpException`, status 499): what reading a request body throws when the client closes its connection, or the connection fails, before the body has arrived; its `cause` is what `dart:io` reported.

### Fixed

- A client that disconnects in the middle of its request body is no longer reported as an unhandled exception and logged as an error: `request.all()`, `validate()`, `bytes()` and the body stream throw `ClientDisconnectedException`, which the exception handler logs once at info level and which a reporter that skips an `HttpException` below 500 skips too (#561).
- `request.queryInt()`, `integer()` and `input<int>()` give the fallback for `NaN`, `Infinity` and a number that overflows to one (`1e999`), as for any other text that is not a number, instead of answering 500 (#562).
- A query string, a form body or a text body with bytes that are not UTF-8 (`?q=%FF`) is read with U+FFFD in their place, as a multipart field already was, instead of answering 500 (#563).
- A form body or query string whose value holds a character that is not percent-encoded (`name=café`, as `curl -d` sends it) keeps the pair, as PHP does; it was dropped.

### Upgrade notes

- New public name: `ClientDisconnectedException`. A reporter that looked for the `HttpException` of `dart:io` to recognise a client that disconnected in the middle of its body now receives `ClientDisconnectedException` for it, with the `dart:io` error as its `cause`.
