### Fixed

- `daravel_mysql`: a write that ran past its time limit, but that the server confirms before the client has stopped it, is a success.
- `daravel_mysql`: when the body of `DB.transaction` sends a `COMMIT` or `ROLLBACK` itself, its later statements fail and are not sent, until it sends `START TRANSACTION` or `BEGIN`. A statement that commits by itself, such as `CREATE TABLE`, is as before, and so is a migration.
- `daravel_mysql`: the first statements of a new connection, `init_commands` included, have `DB_CONNECT_TIMEOUT` as their limit. Past it the connection is closed, and its place in the pool is free.

### Upgrade notes

- Breaking: `daravel_mysql`: a body of `DB.transaction` that sends `COMMIT` or `ROLLBACK` as SQL and then goes on writing gets an error at the next statement. Send `START TRANSACTION` after it, or put the rest in a `DB.transaction` of its own.
- Breaking: `daravel_mysql`: `init_commands` that take longer than `DB_CONNECT_TIMEOUT` (10 seconds by default) now fail the opening of the connection. Raise `DB_CONNECT_TIMEOUT` if yours need more time.
