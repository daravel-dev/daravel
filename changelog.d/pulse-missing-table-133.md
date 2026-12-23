### Added

- `MissingTableErrors`: what a database driver implements to say that an error is a table that does not exist, by the database's own code. The SQLite, PostgreSQL, MySQL and MariaDB drivers do.

### Fixed

- Pulse: the log says that its tables are missing only when one of them is. A missing column, or another table that a trigger or a view uses, was reported the same way; now the database's error is logged as it is.

### Upgrade notes

- New public name: `MissingTableErrors`.
