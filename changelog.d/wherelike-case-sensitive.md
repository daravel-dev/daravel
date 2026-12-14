### Added

- `QueryBuilder` and `ModelQuery` have `whereNotLike` and `orWhereNotLike`, as Laravel's query builder has them, with the same `caseSensitive:` parameter as `whereLike` and `orWhereLike`; `QueryBuilder.whereLike` takes `not:` for `NOT LIKE`, and `QueryBuilder.whereNotLike` takes `boolean:`. The opt-in lint `prefer_sql_identifier` reads the column argument of both new methods (#740).

### Upgrade notes

- `whereLike(column, pattern, caseSensitive: true)` (and `orWhereLike` with it) now compares letter case on SQLite, MySQL and MariaDB, where it ignored case with SQLite's `LIKE` and with the default MySQL and MariaDB collations: a query that relied on it matching `alice` for `Alice` returns fewer rows. On SQLite the pattern is now matched with `GLOB` after Laravel's conversion (`%` to `*`, `_` to `?`, `*` and `?` to themselves), so a `[` in the pattern starts a character class. On MySQL and MariaDB `LIKE BINARY` compares bytes, so `_` matches one byte, not one character outside ASCII. PostgreSQL and the default, case-insensitive form are unchanged (#740).
- New public members of existing classes in `package:daravel`: `QueryBuilder.whereNotLike`, `QueryBuilder.orWhereNotLike`, `ModelQuery.whereNotLike`, `ModelQuery.orWhereNotLike`, and the named parameter `not` of `QueryBuilder.whereLike`. Both classes are final; an application extension on either that declares a method of one of these names is now hidden by the class's own method (#740).

### Fixed

- `whereLike(..., caseSensitive: true)`, and `orWhereLike` with it, on `DB.table(...)` and on model queries was case-insensitive on SQLite, MySQL and MariaDB: it wrote a plain `LIKE`. It now writes what Laravel 12's grammars write: `LIKE BINARY` (and `NOT LIKE BINARY`) on MySQL and MariaDB, and `GLOB` (and `NOT GLOB`) on SQLite with the pattern converted as Laravel's `SQLiteGrammar::prepareWhereLikeBinding` converts it; PostgreSQL keeps `LIKE` (#740).
