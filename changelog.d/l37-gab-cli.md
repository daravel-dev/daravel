### Added

- `dartisan upgrade` to 1.37 names the files that call `truncate()` without `cascade`, which PostgreSQL refuses now for a table that others refer to, and the migrations that name a key which was not made before (`.unique().change()`, `.index().change()`, `table.primary([...])` in `schema.table`).
