### Fixed

- MySQL and MariaDB: a prepared statement belongs to the database it was prepared in; after `USE` it is prepared again. See [Database](docs/guide/database.md#prepared-statements-on-mysql-and-mariadb).
