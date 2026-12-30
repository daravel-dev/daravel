### Fixed

- `dartisan client:flutter --state=…`: the providers, cubits and blocs left out each `map` field that a route declares, so they did not compile when it is required and could not send it when it is not. Only the untyped `body` and `query` are left out now.
