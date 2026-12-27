### Added

- `'<=>'`, equal or both null, is an operator of `where()`, `whereColumn()`, `having()` and the conditions of a join, as in Laravel. MySQL and MariaDB have it; PostgreSQL gets `IS NOT DISTINCT FROM` and SQLite `IS`, Laravel's `whereNullSafeEquals()`.

### Fixed

- `where(column, '<=>', null)` finds the rows whose column is null, as Laravel's does. It compared the column with the text `<=>` and found none, without an error.
- `where(DB.raw("meta->'$.on'"), true)` finds the rows whose JSON holds `true` on MySQL, as Laravel's does: the bool is written into the statement (`= true`). It was sent as `1`, which is no JSON `true`, and no row was found.
