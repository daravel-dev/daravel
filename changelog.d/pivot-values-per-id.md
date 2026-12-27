### Added

- `attach()`, `sync()`, `syncWithoutDetaching()` and `toggle()` of a many-to-many relation take a map of the ids with pivot columns for each, as Laravel's do: `user.sync('roles', {1: {'expires': true}, 2: null})`. The syncs write the columns to the row of an id that is attached already too, in the same transaction, and list it under `updated`, which was always empty.

### Changed

- The `created_at` and `updated_at` of a pivot are dates in JSON (`2026-01-02T03:04:05.000000Z`) as Laravel writes them, not the text of the column (`2026-01-02 03:04:05`).

### Upgrade notes

- A client that reads `pivot.created_at` or `pivot.updated_at` of a many-to-many relation from JSON gets the ISO-8601 date now, not the text of the column. `model.pivot` in Dart holds what the driver gave, as before.
- `created_at` and `updated_at` given in the pivot columns of `attach()` are written as given, as in Laravel. The time of the call replaced them when the relation has `withTimestamps`.
