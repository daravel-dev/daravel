### Fixed

- PostgreSQL: a statement that the server has answered is told as it was answered. When its time limit passed just before and the cancel hung, it was reported as `Query timed out and could not be canceled`, though its rows were written. A connection whose cancel may still be on its way is closed after its work, so that the cancel cannot stop a query of somebody else.
- PostgreSQL: a statement that fails each time it runs (a unique violation) counts in `DB_STATEMENT_CACHE_SIZE`; a connection could keep any number of those on the server.
- PostgreSQL: a query that a connection keeps reads a temporary table that was made after it and has the name of its table. It went on reading the table behind that.
- PostgreSQL: a value that the server refuses (`22P02` and the like) no longer costs a connection its kept statement, and a missing privilege (`42501`) no longer costs the whole pool all of them. A kept statement that ran while another connection changed a table is prepared again before it is used in a transaction.
- PostgreSQL: a table made with `CREATE TEMP TABLE ... AS`, `CREATE TABLE pg_temp.x` or `SELECT ... INTO pg_temp.x` is gone for the next user of the connection, and a `RESET` or `DISCARD ALL` no longer takes the `search_path`, time zone and other settings of the connection away from them.
- PostgreSQL: a connection that does not answer when its session is reset holds up its caller for `DB_CONNECT_TIMEOUT` once, not twice; a caller that waits for it gets `PoolExhaustedException` then. A pool that is closing no longer starts work on a connection that was being reset.
- PostgreSQL: a script that runs out of time behind the `BEGIN` it goes with fails with a `TimeoutException`, and no longer says that it waited for a connection.
