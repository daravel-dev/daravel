### Fixed

- Activity log: `CreateActivityLogTable` makes its table on `ACTIVITY_LOGGER_DB_CONNECTION`, and a rollback drops it there. It was made on the default connection, and logging an activity then failed.

### Upgrade notes

- Breaking: with `ACTIVITY_LOGGER_DB_CONNECTION` naming another connection than the default, `CreateActivityLogTable` now creates and drops `activity_log` on that connection. An application that has run it keeps the table on the default connection, and `migrate` does not move it: the log says so when an activity cannot be written. Run `delete from migrations where migration = '2026_10_28_000000_create_activity_log_table'` on the default connection, then `dartisan migrate`. If you made the table on that connection yourself, or Laravel did, it is kept, but `migrate:rollback` and `migrate:reset` now drop it.
