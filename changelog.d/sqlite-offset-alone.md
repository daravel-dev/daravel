### Fixed

- `offset()` without a `limit()` works on SQLite: it was a syntax error there, as it is in Laravel. MySQL and MariaDB, which take no offset alone either, and PostgreSQL ran it already.
