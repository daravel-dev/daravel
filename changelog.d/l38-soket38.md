### Added

- `Application.handle(answered: …)`: called with the response while the request's scope is still open, for a caller that ends the request itself (`TestClient` does).

### Upgrade notes

- `daravel_test`: `terminate()` of a middleware and the callbacks of `request.defer` have run when a call of `TestClient` returns, as in Laravel's tests. In process, its default, they never ran. A test that called `request.takeDeferred()` after such a call finds nothing left, and one whose deferred work needs a service it did not fake sees that work run.
- `daravel_test`: a test over a socket (`DARAVEL_TEST_TRANSPORT=socket`) whose handler leaves an unawaited future that fails before the call returns is red, as it is in process. The server only logged the error, and the test passed. Await that future, or handle its error.

### Fixed

- `TestClient` over a socket (`DARAVEL_TEST_TRANSPORT=socket`): a streamed body that stops half way fails the call with the server's reason, not with `Connection closed while receiving data` alone.
- `HEAD` of a streamed response whose length is not known (`Response.stream`, `streamDownload`, `streamJson`) declares no `Content-Length`. It said `0`, which is not the length of its `GET`: a cache or a download tool took the body for empty.
- `TestClient` over a socket: a request made inside a `DB.transaction` of the test is part of it, and the requests after it are not. The server of a test belonged to the zone of its first request, so when that one was made in a transaction every later request ended in a 500 once the transaction was over.
- `TestClient` over a socket gives a response header that is not ASCII as the text the application set (`Zoë`), not one character for each of its bytes.
