### Changed

- The migration that makes the `cache` and `cache_locks` tables declares `expiration` as a big integer, as Laravel does since 12.55.

### Upgrade notes

- `cache.expiration` and `cache_locks.expiration` are big integers in a new database, as in one that Laravel 12.55 or later made. A database that has the tables already keeps its 32-bit columns and works on as before, until 19 January 2038: an entry without an end is written to end on that day at the latest. `schema:diff` tells the difference; a migration with `table.bigInteger('expiration').change()` for both tables takes it away.
