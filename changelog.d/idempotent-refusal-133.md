### Fixed

- `.idempotent()` in a transaction around the route: when that transaction is lost before the route begins (a deadlock that a middleware caught), or its `COMMIT` fails after any refusal that a client may repeat, the answer is a `503` with `Retry-After` instead of a `500`. An error of the application in a later try of `DB.transaction(attempts:)` is a `500` again.
