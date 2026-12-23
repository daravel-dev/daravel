### Fixed

- MySQL and MariaDB: an empty `DB_SSLROOTCERT=` counts as not set, so the CA in `MYSQL_ATTR_SSL_CA` is used and the server's certificate checked with it, in `dartisan adopt` too.
