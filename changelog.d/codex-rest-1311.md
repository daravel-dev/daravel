### Fixed

- `DARAVEL_ENGINE=native`: a streamed answer whose stream was read before (a middleware that inspects answers with `response.bodyBytes()` and passes them on) closes the connection and is logged as a failed write, as with `dart:io`. The request waited until the client went.
- `.idempotent()` routes: when a middleware reads the body with `request.bodyStream()`, a request with another body under the same key no longer gets the answer of the first one. Nothing is left to compare then, so every repeat with a body gets a 409 with `Idempotency-Replayed: true` and does not run, and the log says what to do: give what the middleware read to `IdempotentMiddleware.compareBody`, and a repeat of the same body gets the stored answer, another one its 422.
