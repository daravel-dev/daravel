### Fixed

- Work that a request left behind and that asks for a `scoped` service after the request has ended gets its `StateError` ("Scope … is already disposed") before the service is built. The factory ran first, and what it opened was never closed.
- `runDetached` lets go of one-shot timers that have fired. Each one was kept until the application stopped, so an application that starts one per request held one more object for every request.
