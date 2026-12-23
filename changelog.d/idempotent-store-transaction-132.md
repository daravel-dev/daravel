### Changed

- `.idempotent()` on a `database` store, with a transaction around the route on the same connection: when the database gives that transaction up before the handler began (a deadlock), the answer is a `503` with `Retry-After` instead of a `500`. `DB.transaction(attempts:)` tries again as before.

### Fixed

- Idempotency on a `database` store: inside a transaction on the same connection, the second look for a finished request reads the rows as they are now, and where that transaction cannot see them (PostgreSQL at `REPEATABLE READ`) the answer is a `503` with `Retry-After`.
