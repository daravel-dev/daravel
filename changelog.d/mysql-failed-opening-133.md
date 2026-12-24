### Fixed

- MySQL and MariaDB: a new connection whose first statements fail (a wrong `DB_INIT_COMMANDS`, an `onConnectionOpen` that throws) is closed. It stayed open, outside the pool, one more with each attempt.
