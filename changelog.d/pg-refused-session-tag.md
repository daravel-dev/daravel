### Fixed

- PostgreSQL: a server that refuses a statement that identifies the session (`set_config('application_name', ...)` or the read of `pg_stat_activity`, sent when a connection opens since 1.30.0) no longer fails the connection. The connection and `LISTEN` work without it, one line on standard error per driver says so, and such a session is never listed in `openSessions()`, so nothing ends it when its worker crashes or is killed. A connection the server closes meanwhile still fails (#1015).
