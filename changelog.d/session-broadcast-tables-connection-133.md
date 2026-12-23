### Fixed

- `CreateSessionsTable` makes its table on `SESSION_CONNECTION` with `SESSION_DRIVER=database`, and `CreateBroadcastingTables` on `REVERB_SCALING_CONNECTION` with the `database` scaling driver. They were made on the default connection, where nothing reads them.

### Upgrade notes

- Breaking: with `SESSION_CONNECTION` or `REVERB_SCALING_CONNECTION` naming another database connection than the default, `CreateSessionsTable` and `CreateBroadcastingTables` now create their tables on that connection, and `migrate:rollback` and `migrate:reset` drop there only those that are empty: one with rows stays, and the log names the statement that drops it. An application that has run them keeps the tables on the default connection, and `migrate` does not move them: the log says that they are missing. Run `delete from migrations where migration = '2026_10_29_000000_create_sessions_table'` (or `'0001_01_01_000003_create_broadcasting_tables'`) on the default connection, then `dartisan migrate`. If you made the tables on that connection yourself, or Laravel did, `migrate` keeps them.
