### Fixed

- `Cache.replace` on the `database` store returns true only when it stored the value. When the key was missing and another request added it at that moment, it returned true although its own value was not stored. On MySQL and MariaDB, inside a transaction that began before the key was added, it could also return false for a key that holds the same value. A key that is missing now costs one statement on PostgreSQL and SQLite; MySQL and MariaDB, which count changed rows only, look again with the row locked.
