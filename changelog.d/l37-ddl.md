### Upgrade notes

- SQLite: a migration that drops a column and adds one of the same name in one `Schema.table` gives an empty column, or its default, as PostgreSQL and MySQL do. Where the change rebuilt the table, the new column had the old values. Rename the column instead, or leave out the drop, to keep them.

### Fixed

- SQLite: a `Schema.table` that drops every column a table has and adds new ones, `id()` among them, keeps the rows. It gave an empty table, and the migration was recorded as run. A table `WITHOUT ROWID`, whose rows nothing numbers, is refused as long as it has rows.
- SQLite: a migration that rebuilds a table takes `Ä` and `ä` for two columns, and for two tables, as SQLite does: only ASCII letters are the same in both cases. The values of one were written over those of the other, and dropping one dropped both.
- SQLite: `dropForeign()` drops the foreign key of the name it is given. A second key on the same column, whatever its name, went with it.
- SQLite: a migration that rebuilds a table and fails while it asks whether foreign keys are off turns them on again. The connection went on without them, and took rows that refer to nothing.
- SQLite: a migration that rebuilds a table inside a transaction finds the rows an `ON DELETE` action would take also where a temporary table has the name of the table they are in. They were deleted, or lost their key.
- `Migrator.fresh()` inside `Migrator.locked()` asks whether it still has the lock before it drops the tables, and ends with a `MigrationLockException` when not. A process whose lock connection had broken dropped the tables that the next one was making.
- `migrate:rollback` and `migrate:reset` that waited for a migration of a process that had lost the migration lock end with a `MigrationLockException` when that migration is newer than the one they are about to take back. They took back the older one and left the newer recorded on tables that were gone. Run the command again: it finds the last batch.
- `migrate:rollback` deletes the row of the migration it took back and no other. On MySQL and MariaDB, whose collation takes `create_A` and `create_a` for one name, the row of the other went too, and the next `migrate` ran it again.
