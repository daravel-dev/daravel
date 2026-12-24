### Added

- `DB_SOCKET` for MySQL and MariaDB, as in Laravel (`unix_socket`, also in `DB_URL` and the other URLs of a connection): the file of the Unix socket of a server on the same machine, which wins over `DB_HOST`. PostgreSQL has had it as a path in `DB_HOST`. For a short `INSERT` that saves about four fifths of what the system does to send it. A CA alone (`MYSQL_ATTR_SSL_CA`) asks no TLS of a socket, as on PostgreSQL; `DB_SSLMODE` still does. `dartisan adopt` takes it over.
- The native engine's own core carries database connections over Unix sockets as well, on Linux; they went through `dart:io` before. A connect that finds the server's queue full waits for its place, up to `DB_CONNECT_TIMEOUT`.
- `dartisan doctor` notes a database on this machine that is reached over TCP, with the setting for its Unix socket.

### Upgrade notes

- `DB_SOCKET` in a `.env` that came from Laravel was ignored for MySQL and MariaDB, and now takes the connection away from `DB_HOST`, and from the host of a `DB_URL` too. Remove it, or leave it empty, to stay with TCP.
