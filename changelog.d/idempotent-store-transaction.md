### Fixed

- `.idempotent()` on a `database` store, with a transaction around the route on the same connection: the second look for a finished request reads the rows as they are now. Where that transaction cannot see them (PostgreSQL at `REPEATABLE READ`), or the database gives it up before the handler began (a deadlock), the answer is a `503` with `Retry-After`; `DB.transaction(attempts:)` tries again after a deadlock on MySQL and MariaDB.
