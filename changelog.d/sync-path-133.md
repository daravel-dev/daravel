### Changed

- A request on the native engine (`DARAVEL_ENGINE=native`) whose handler and middleware have nothing to wait for is answered without a future on its way through the server. The order stays: the answer, `terminate()` and the deferred work, then the end of the request's scope.
