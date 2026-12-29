### Upgrade notes

- What a listener of `DB.listen` or `DB.whenQueryingForLongerThan` throws comes out of the query as it is, as in Laravel, where it was wrapped in a `QueryException`. A listener that throws on purpose, to stop a page with too many queries, say, is caught by the type it throws, and no longer with `on QueryException`.

### Fixed

- SQLite: a script of `DB.unprepared` that begins a transaction (`BEGIN; INSERT ...; COMMIT`) and fails before its `COMMIT` no longer leaves that transaction open on the one connection that all requests of the isolate share. What other requests wrote next was told to them as saved, but was part of it, held the write lock of the file, and was gone with the next `ROLLBACK` or restart. It is rolled back now before the error is told. A transaction that was open before the script stays open.
- SQLite: `DB.insertGetId` with SQL that writes no row (`INSERT OR IGNORE`, `ON CONFLICT DO NOTHING`, an `INSERT ... SELECT` that finds none) returns `null`, as on MySQL and MariaDB, and no longer the key of the last row that somebody else inserted, in whatever table. `DB.table(...).insertGetId(...)` was not affected.
- SQLite: an `INSERT OR FAIL` or `UPDATE OR FAIL` that failed counts as a write that may have saved something, for SQLite keeps the rows before the one that broke the rule. Run on another connection within a `DB.transaction`, it was taken for nothing: an outage of the transaction around it was then answered with `503`, try again, and an `.idempotent()` route gave its key back, although rows were saved.
- `ConnectionConfig.fromUrl` decodes the name of the database once, as `DB_URL` always did: `pgsql://db/sales%2541` is the database `sales%41`, where it became `salesA`, and a name with a `%` in it (`sales%25`) was refused as malformed.
- What a query listener throws is no longer taken for a failure of the query, which has run by then. A write on another connection within a `DB.transaction` was not counted as saved, so that an outage afterwards was answered with `503`, try again. The listeners behind the one that throws hear of the query too.
