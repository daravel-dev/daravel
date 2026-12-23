### Fixed

- A query runs as it was when it was called. `get`, `exists`, `paginate`, `chunk`, `chunkById`, `lazy`, `streamJson`, `insert`, `insertOrIgnore`, `insertGetId`, `upsert`, `updateOrInsert` and `truncate` read the builder, and an insert its rows, again after they had waited for a connection or a page: a condition or a table set for the next query meanwhile was part of this one, and `updateOrInsert` could insert into another table than the one it had looked in.
- A subquery counts as it was when it was given to `whereIn`, `whereExists`, `joinSub`, `fromSub`, `selectSub` or `union`: a condition added to it afterwards changed the outer query and every `clone()` of it. The same holds for the builder of a nested group.

### Upgrade notes

- Breaking: a condition added to a subquery after it was given to another query no longer reaches that query. Finish the subquery first.
