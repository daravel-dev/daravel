### Upgrade notes

- Breaking: on MySQL and MariaDB, a `DB.transaction` whose body catches a deadlock (1213, or 1020 on MariaDB 11.6 and newer) and goes on now fails with that error, and with `attempts:` runs again. It returned normally before, although the server had already undone everything written before it. Catch the error around `DB.transaction`, not inside it.

### Fixed

- MySQL and MariaDB: after a deadlock (1213) inside `DB.transaction`, statements the body still sent, or had waiting behind the failed one, ran outside the transaction and stayed in the table, whether the transaction then succeeded or failed. They are no longer sent: they fail with the error that ended the transaction, which then rolls back, drops its `afterCommit` callbacks and runs its `afterRollback` ones. The same goes for MariaDB's error 1020, "Record has changed since last read".
- MariaDB 11.6 and newer (`innodb_snapshot_isolation` is on by default there): error 1020 is retried by `DB.transaction(..., attempts:)`, as a deadlock is.
- A deadlock in a nested transaction, caught by the outer one, is retried by the `attempts:` of the outermost; it failed with a `StateError`.
