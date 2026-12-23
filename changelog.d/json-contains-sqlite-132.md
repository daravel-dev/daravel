### Fixed

- SQLite: `whereJsonContains` finds a list (`['admin', 'editor']`: every element is there) and a map (`{'address': {'city': 'Bandung'}}`: part of the object), as PostgreSQL and MySQL do. Neither matched any row, so with `not: true` every row matched. A path to a single value (`meta->lang`) no longer fails with "malformed JSON".
- PostgreSQL: `update({'meta->null': 'x'})` writes the key `null` of a JSON column. It failed with error 22004.

### Upgrade notes

- Breaking: on SQLite, `whereJsonContains(column, 'dark')` looks for a plain value in a list, or as the whole JSON value, and compares its type, as PostgreSQL and MySQL do. It also matched the value of any key of an object (`{"theme": "dark"}`), and `1` matched `true`. Name the key instead: `where('settings->theme', 'dark')` or `whereJsonContains('settings', {'theme': 'dark'})`.
- Breaking: on SQLite, `whereJsonContains(column, value, not: true)` leaves out the rows whose column or path is `NULL`, as PostgreSQL and MySQL do. To keep them, group it with a `whereNull`: `where((QueryBuilder q) => q.whereJsonContains('tags', 'a', not: true).orWhereNull('tags'))`.
