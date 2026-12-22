### Fixed

- MySQL and MariaDB: a deadlock (1213, or 1020 on MariaDB) that the server reports for a statement just past its time limit, while the client is stopping it, ends the transaction too. The body got the timeout, and when it caught that and went on, its later statements ran outside the transaction and stayed in the table. They are no longer sent now, and the transaction fails.
- MySQL and MariaDB over TLS: a server that sends data before the TLS handshake is refused. The connection fails with `The server sent data before the TLS handshake`.
