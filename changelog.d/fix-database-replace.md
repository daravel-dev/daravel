### Fixed

- `Cache.replace` on the `database` store returns true only when it stored the value. When the key was missing and another request added it at that moment, it returned true although its own value was not stored. On MySQL, inside a transaction that began before the key was added, it could also return false for a key that holds the same value. A key that is missing now costs one statement on PostgreSQL and SQLite. MySQL and MariaDB, which count only the rows a statement changed, look again, and lock the row in a short transaction when another request wrote to it meanwhile.
