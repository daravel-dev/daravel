### Fixed

- Pulse: `db:transfer` makes the tables of `CreatePulseTables` on its target when `PULSE_DB_CONNECTION` (or `CreatePulseTables(connection: ...)`) names a connection, and copies their rows. It made nothing there, left the rows out with a note, and could create the tables on that connection. `schema:diff` works then too; it exited 2, also when the setting named the default connection.

### Upgrade notes

- Breaking: with Pulse on another connection than the default, `migrate:rollback` and `migrate:reset` drop its tables only when they are empty: one with rows stays, and the log names the statement that drops it.
