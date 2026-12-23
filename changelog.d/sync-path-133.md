### Changed

- A request on Daravel's own native core (`DARAVEL_ENGINE=native`, `HTTP_NATIVE_BACKEND=core`) whose handler and middleware have nothing to wait for is answered without a future on its way through the server. Not with `HTTP_CANCEL_ON_TIMEOUT=enforce`, which runs every route under a cancellation token. The order stays: the answer, `terminate()` and the deferred work, then the end of the request's scope.
