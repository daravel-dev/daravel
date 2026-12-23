### Fixed

- PostgreSQL: when the server ends a connection while queries sent to it wait unread, its system resets the connection. The driver now reads what the server said before that. So the error is the server's own, such as `57P01` (`terminating connection due to administrator command`), and not `Connection reset by peer` or `Broken pipe`, and with `DB_PGSQL_SHARED_READS` the reads it had not begun run once more instead of failing together. Under TLS that holds for up to about 8 KB of unread answers; behind more, the error stays that of the socket.
