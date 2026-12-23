### Fixed

- `Cache.remember` and `Cache.flexible`: a request that waits for a value another one computes no longer gets an error that comes from the end of that other request ("Scope … is already disposed", when its client got the `503` of the timeout and its loader then asked for a scoped service or the user). One of those that wait computes the value then, for all of them. An error of the work itself still reaches each of them, as before.
- Route model binding by another column (`{post:slug}`): the column types it reads once per table are read outside the request that comes first, and a transaction reads them for itself. Requests that came meanwhile could get the error of that request's ended scope or finished transaction.
- With `APP_DEBUG=true` a query that a request left behind (an unawaited future, a timer) failed with "Scope … is already disposed" once the answer was out. It runs, as it does without `APP_DEBUG`.
- The server version read for a limited eager load, the dashboards of `daravel_horizon` and `daravel_reverb`, the token fetches of `daravel_google` and the Midtrans lookups of `daravel_payments` are shared by the requests that need them, and no longer run in the scope of the first one: their queries and log lines do not carry its request id.

### Added

- `SharedResult.detached(compute, name: ...)` starts work that several requests wait for outside the request that came first.
