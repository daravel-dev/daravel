### Changed

- Breaking: `insert`, `insertOrIgnore`, `insertGetId` and `upsert` on a query with a `where`, `join`, `having`, `limit`, `offset`, `union` or `fromSub` throw an `UnsupportedError` before anything is written. They wrote the rows and left the condition out, as Laravel does. `updateOrInsert` with conditions, and models with global scopes, work as before.

### Upgrade notes

- Breaking: an `insert` or `upsert` on a query with a condition, also on the builder of a relation, throws an `UnsupportedError`. Put the value into the row, or use `update()`.
