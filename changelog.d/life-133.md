### Fixed

- `Container.singleton(factory, keepsScoped: true)`: the timeout or the cancel of the request that asked first no longer reaches the `Future` that the factory gives, which others wait for too, as with any other singleton.
