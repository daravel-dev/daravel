### Fixed

- PostgreSQL: a connection is reset for its next user after every statement that may have changed its session. A `SET` counts as limited to its transaction only when that is certain; the same goes for `set_config()`, cursors, temporary tables and what a `DO` block or a `CALL` does.
- PostgreSQL: a statement is sent with the values its list held when it was called, also when it waits for a connection first.
- PostgreSQL, Daravel's own client: `ROLLBACK TO` goes back to the savepoint its caller means when two have the same name; nothing is sent while the cancel of an earlier statement is on its way; an answer that came whole stays the answer when the connection then ends; the first statements of a new connection have the connect timeout as their limit.

### Upgrade notes

- Breaking: PostgreSQL, Daravel's own client: when the body of `DB.transaction` sends `COMMIT` or `ROLLBACK` as SQL, its later statements fail and are not sent, and the transaction fails, unless the same script begins another (`COMMIT; BEGIN`). They were saved one by one before. Return from the body to commit, and throw to roll back. A migration goes on as before.
