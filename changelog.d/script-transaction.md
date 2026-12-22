### Fixed

- MySQL and MariaDB: when a script (`DB.unprepared`) outside `DB.transaction` fails or is stopped at a timeout, its connection is closed instead of going back to the pool. One that had stopped inside a transaction of its own, before the `COMMIT`, left it open for the next query, with its locks and what the script had `SET`. The PostgreSQL pool already closes a connection left inside a transaction.
