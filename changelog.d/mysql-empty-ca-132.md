### Fixed

- MySQL and MariaDB: an empty `DB_SSLROOTCERT=` counts as not set, so the CA in `MYSQL_ATTR_SSL_CA` is used and the server's certificate checked with it, in `dartisan adopt` too.

### Upgrade notes

- Breaking: MySQL and MariaDB with an empty `DB_SSLROOTCERT=`, a `MYSQL_ATTR_SSL_CA` and no `DB_SSLMODE` now connect with TLS and check the certificate and the host name. Remove `MYSQL_ATTR_SSL_CA`, or set `DB_SSLMODE=disable`, for a server without TLS.
