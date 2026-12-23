### Fixed

- `daravel_mysql`: with `statement_timeout_mode` `client` (also when the server refuses the variable) a statement that ran past `DB_QUERY_TIMEOUT` fails with `StatementTimeoutException`, as in `server` mode, with `timeout` set and `code` null. A statement stopped by the shorter limit of its request or job is as before.

### Upgrade notes

- Breaking: `daravel_mysql`: in `client` mode the `previous` of that `QueryException` is a `StatementTimeoutException`, no longer a `MySQLClientException`. Catch the former in both modes.
