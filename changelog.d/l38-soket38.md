### Added

- `Application.handle(answered: …)`: called with the response while the request's scope is still open, for a caller that ends the request itself (`TestClient` does).

### Upgrade notes

- In a test, `terminate()` of a middleware and the callbacks of `request.defer` run before a call of `TestClient` returns, as on a server. A test that called `request.takeDeferred()` after such a call finds nothing left, and one whose deferred work needs a service it did not fake sees that work run.

### Fixed

- `TestClient` in process, its default, never ran `terminate()` of a middleware nor the callbacks of `request.defer`, which it did over a socket. Both have run, after the body was read, when the call returns, as in Laravel's tests.
