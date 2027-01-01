### Added

- `Application.handle(answered: …)`: called with the response while the request's scope is still open, for a caller that ends the request itself (`TestClient` does).

### Upgrade notes

- In a test, `terminate()` of a middleware and the callbacks of `request.defer` run before a call of `TestClient` returns, as on a server. A test that called `request.takeDeferred()` after such a call finds nothing left, and one whose deferred work needs a service it did not fake sees that work run.
- A test that runs over a socket (`DARAVEL_TEST_TRANSPORT=socket`) and whose handler leaves an unawaited future that fails before the call returns is red now, as it is in process: await that future, or handle its error.

### Fixed

- `TestClient` in process, its default, never ran `terminate()` of a middleware nor the callbacks of `request.defer`, which it did over a socket. Both have run, after the body was read, when the call returns, as in Laravel's tests.
- `TestClient` over a socket (`DARAVEL_TEST_TRANSPORT=socket`) fails with an error that a handler left to nobody, as it does in process: the server only logged it and the test passed. A streamed body that stops half way fails the call with the server's reason instead of `Connection closed while receiving data` alone.
- `HEAD` of a streamed response whose length is not known (`Response.stream`, `streamDownload`, `streamJson`) declares no `Content-Length`. It said `0`, which is not the length of its `GET`: a cache or a download tool took the body for empty.
- `TestClient` over a socket: a request made inside a `DB.transaction` of the test is part of it, and the requests after it are not. The server of a test belonged to the zone of its first request, so when that one was made in a transaction every later request ended in a 500 once the transaction was over.
- `TestClient` over a socket gives a response header that is not ASCII as the text the application set (`Zoë`), not one character for each of its bytes.
