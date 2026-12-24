### Fixed

- `Container.singleton(factory, keepsScoped: true)`: the timeout or the cancel of the request that asked first no longer reaches the `Future` that the factory gives, which others wait for too, as with any other singleton.
- An HTTP engine whose listener fails as soon as it is told to close no longer leaves an uncaught error behind: the stop logs it and drops the connections, as for one that fails later.
- The native engine's own core: a client that leaves while a streamed answer waits for its next part no longer ends the isolate when the source then fails (a query, an upstream). The error is one of that request, as on `dart:io`.
