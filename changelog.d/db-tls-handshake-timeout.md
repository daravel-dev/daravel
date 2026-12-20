### Fixed

- PostgreSQL: a TLS handshake the server never answers is ended by `DB_CONNECT_TIMEOUT` and its connection closed. Before, the connect failed at the timeout, but the handshake kept its socket open and held the process from exiting. Daravel now requires `package:postgres` 3.7.2, which ends it.
- MySQL and MariaDB: closing the driver (`MySqlDriver.close()`) ends a connect under way, even one the server stopped answering in the TLS handshake or a statement of the connect, and `connect()` fails with `MySQLClientException` (`Connection closed`). That includes a connect whose probe query was answered after the `close()`, which kept the closed pool before. Previously `close()` returned and left that connect running until `DB_CONNECT_TIMEOUT`. The vendored MySQL client changed for this: its pool's `close()` also ends the connections it is opening.

### Upgrade notes

- `daravel` and `daravel_scout` now require `postgres: ^3.7.2` (was `^3.5.20`).
