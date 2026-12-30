### Upgrade notes

- `chunk()`, `chunkById()` and `lazy()` (and `streamJson()`, an Excel export from a query) keep to the `limit()` and `offset()` of their query, where they read every row of it: a walk that carries a limit which had no effect now ends there. A size below 1 is an `ArgumentError`, also the 0 with which `chunk()` and `chunkById()` did nothing.
- `whereAny()` and `orWhereAny()` over an empty list of columns match no row (`0 = 1`), as `whereIn()` of an empty list, where Laravel and the releases before leave the condition out. A search over columns that are worked out at run time finds nothing when there are none: leave the call out where it has to find every row.
- Breaking: `DB.table(...).truncate()` on PostgreSQL no longer adds `CASCADE`, which Laravel adds by default: a table that a foreign key of another one refers to is refused with a `QueryException` (`cannot truncate a table referenced in a foreign key constraint`), as on MySQL and MariaDB, and nothing is emptied. A seeder or a test that means the other tables too writes `truncate(cascade: true)`.

### Fixed

- `chunk()`, `chunkById()` and `lazy()` on a query with `limit()` or `offset()` read the rows that `get()` gives, as Laravel's `chunk()` and `chunkById()` do. `chunk()` and `lazy()` replaced both by those of their pages, so that a worker told to take two jobs took them all; `chunkById()` forgot the limit and passed over as many rows again, unread, at every page.
- `cursorPaginate()` on a query with `offset()` passes over those rows on the first page alone. Every later page left out as many rows again, which no page showed.
- `lazy()` and `chunk()` refuse a size below 1 before they read: `lazy(0)` sent the same empty query for ever, and a negative size gave the same rows again and again.
- `whereRaw()`, `selectRaw()`, `havingRaw()`, `orderByRaw()` (with their `or` forms) and `DB.raw()` keep the bindings as they are when called. They held the caller's own list, so that a list filled anew for the next query changed the one before, also a subquery that another query held already: a delete removed the rows of the next batch.
- `whereAny([], ...)` is no condition that vanishes: with an empty list of columns it was left out, and a `delete()` or `update()` behind it wrote the whole table. `whereAll([])` and `whereNone([])` hold for every row, as before.
- `DB.table(...).find(id)` on a query with an `orWhere` gives the row of that id or null. The id was a condition of the last branch only, so that `where(a).orWhere(b).find(999)` gave another row; `delete(id)` was right already. Without an `OR` the SQL is as before.
- `DB.table(...).updateOrInsert()` inserts the row when another connection deletes it between its two statements. The update wrote no row then, and the caller was told `true` for a record that was not there. One more query is sent only after an update that changed nothing.
- `DB.table('customers').truncate()` on PostgreSQL empties that table and no other. Its `CASCADE` emptied every table with a foreign key to it as well, whatever the `ON DELETE` of that key said and also the rows that referred to nothing, and the caller was told of a success.
