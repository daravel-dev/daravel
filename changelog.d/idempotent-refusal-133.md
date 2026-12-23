### Fixed

- `.idempotent()` on a `database` store in a transaction around the route on the same connection: when MySQL or MariaDB ended that transaction before the route began (a deadlock that a middleware caught), or its `COMMIT` fails after a `409` with `Retry-After`, the answer is a `503` with `Retry-After` instead of a `500`. An `Error` of the application, such as a `StateError`, in a later try of `DB.transaction(attempts:)` is a `500` and no longer such a `503`.
