### Fixed

- `CreateSessionsTable` makes its table on `SESSION_CONNECTION` with `SESSION_DRIVER=database`, and `CreateBroadcastingTables` on `REVERB_SCALING_CONNECTION` with the `database` scaling driver; a rollback drops them there. They were made on the default connection, where nothing reads them.

### Upgrade notes

- Breaking: with `SESSION_CONNECTION` or `REVERB_SCALING_CONNECTION` naming another database connection than the default, `CreateSessionsTable` and `CreateBroadcastingTables` now create and drop their tables on that connection. An application that has run them keeps the tables on the default connection, and `migrate` does not move them: the log says that they are missing. Run `delete from migrations where migration = '2026_10_29_000000_create_sessions_table'` (or `'0001_01_01_000003_create_broadcasting_tables'`) on the default connection, then `dartisan migrate`. If you made the tables on that connection yourself, or Laravel did, they are kept, but `migrate:rollback` and `migrate:reset` now drop them.
