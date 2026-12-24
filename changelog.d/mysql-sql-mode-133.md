### Fixed

- MySQL and MariaDB: a prepared statement is read by the `sql_mode` it was prepared under; after a `SET` of `sql_mode` it is prepared again, so that `||` and `"a"` mean what the new mode says. See [Database](docs/guide/database.md#prepared-statements-on-mysql-and-mariadb).
