### Fixed

- Horizon: `CreateHorizonTables` makes its tables on `HORIZON_STORE_CONNECTION` with `HORIZON_STORE=database`. They were made on the default connection, so nothing the workers recorded was kept and the dashboard stayed empty.

### Upgrade notes

- Breaking: with `HORIZON_STORE=database` and `HORIZON_STORE_CONNECTION` naming another connection than the default, `CreateHorizonTables` now creates its tables on that connection, and `migrate:rollback` and `migrate:reset` drop there only those that are empty: one with rows stays, and the log names the statement that drops it. An application that has run it keeps the tables on the default connection, and `migrate` does not move them: the log says that the tables are missing. Run `delete from migrations where migration = '0001_01_01_000010_create_horizon_tables'` on the default connection, then `dartisan migrate`. If you made the `horizon_*` tables on that connection yourself, `migrate` keeps them.
