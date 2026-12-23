### Fixed

- Dartisan: `db_query` of `mcp:serve` stops a statement after 10 seconds on SQLite too, as the guide says. It ran until it ended, and the server answered nothing meanwhile.

### Changed

- `daravel` and `dartisan_cli` now require `sqlite3: ^3.9.0` (was `^3.8.0`), which can interrupt a statement.
