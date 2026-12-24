### Fixed

- A request body that is read for the first time after the request was answered (a handler that runs on past its timeout, a `terminate()`) is a `StateError` that says so, on `dart:io` and on both libraries of the native engine. It was an empty body: validation refused fields that the client had sent, and a handler without validation could save nothing in their place. A body that was read before the answer stays, a request without a body has none as before, and one over its limit is still a `413`. The native engine reads a body of up to `HTTP_NATIVE_INLINE_BODY` together with the request: that one can still be read, since it is what the client sent.

### Upgrade notes

- Breaking: `request.body()`, `all()`, `input()`, `bytes()`, `bodyStream()`, `validate()` and the others that read the body throw a `StateError` when they are the first to do so after the answer. A middleware that logs the input in `terminate()` meets it for a request whose handler did not read the body: read it in `handle()`.
