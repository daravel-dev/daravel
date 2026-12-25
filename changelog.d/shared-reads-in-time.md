### Fixed

- MySQL and MariaDB with `DB_MYSQL_SHARED_READS`: a read that was stopped for the others of its batch, and waited to run once more, hears that its time is up when it is. It waited without a limit for the `KILL` to be answered, up to five seconds, and for another one that ran again in front of it.
- MySQL and MariaDB: a pool that has been closed opens no connection any more. A query that still waited for one when the pool had closed got a new one, which stayed open until the process ended. That needed a query timeout shorter than the connect timeout.
- PostgreSQL with `DB_PGSQL_SHARED_READS`: a read is no longer told `57014 canceling statement` when several late cancels of Daravel's own, sent on its connection for others, hit it one after the other.
