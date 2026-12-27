### Changed

- `dartisan db:transfer` reads a table by its whole primary key, also one of several columns or of a text or a UUID: each chunk begins behind the last key of the one before it, in the order of the key's index. Such a table was read by offsets, so the time grew with the square of its rows. Offsets are left for a table without a primary key, for a key that SQLite lets be `NULL`, and on PostgreSQL, MySQL and MariaDB for a key with a column that is not a whole number, a text or a UUID.
