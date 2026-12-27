### Changed

- `dartisan db:transfer` reads a table by its whole primary key, also one of several columns or of a text or a UUID: each chunk begins behind the last key of the one before it, in the order of the key's index. Such a table was read by offsets, so the time grew with the square of its rows. Offsets are left for a table without a primary key, for a key that SQLite lets be `NULL` or that names a collation of its own, for a PostgreSQL table that others inherit from, and on PostgreSQL, MySQL and MariaDB for a key with a column that is not a whole number, a text or a UUID, or is a `TINYINT(1)`.

### Fixed

- `dartisan db:transfer` lost rows, or copied some twice, where a page ended inside keys that its order holds for one: a PostgreSQL table with rows of an inheriting one under the same key, a MySQL `ENUM` key whose values have the letters `int`, a SQLite `INT PRIMARY KEY` with more `NULL`s than a chunk has rows. The rows of a PostgreSQL table that inherits from another came twice when both were copied: once with the parent, once with their own table.
