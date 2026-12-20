### Added

- `QueryBuilder.groupLimit(value, column)`, as Laravel's: at most `value` rows (after the query's offset) for each value of `column`, in the query's order, through `ROW_NUMBER() OVER (PARTITION BY ...)` in a subquery whose row number (`laravel_row`) is dropped from the rows read. A server without window functions (MySQL before 8.0.2, MariaDB before 10.2, SQLite before 3.25) is refused with an `UnsupportedError` before the query runs; its version is read once per connection (#869).

### Fixed

- A `limit` or `offset` inside an eager-load constraint (`with_({'comments': (q) => q.latest().limit(5)})`, `load`) applied to the whole batch of up to 500 parents, so five comments were loaded in total and the other parents' relations were silently left empty or short. It now applies to each parent, as in Laravel 11, for `HasMany`, `HasOne` (and `ofMany`), `BelongsToMany` with its pivot, `HasManyThrough`, `HasOneThrough`, `MorphMany`, `MorphOne`, `MorphToMany`, `MorphedByMany`, `BelongsTo` and `MorphTo`: the constraint's orders number each parent's rows, ties going by the related primary key in the direction of the last order (ascending without one). The row number never reaches a model's attributes, `toJson()` or dirty state; a query that is not an eager load keeps its plain `LIMIT` (#869).

### Upgrade notes

- An eager-load constraint with a `limit` or `offset` now returns that many related models per parent instead of that many in total (`limit(5)` on 100 posts can load 500 comments, not 5), and on a server without window functions (MySQL 5.7, MariaDB 10.1, SQLite before 3.25) such an eager load throws an `UnsupportedError` instead of returning partial data. Each limited eager load on MySQL, MariaDB or SQLite reads the server version once per connection (`SELECT VERSION()`, `sqlite_version()`), which query listeners see. `QueryAst` has a new `groupLimit` field and the library a new `GroupLimit` class.
