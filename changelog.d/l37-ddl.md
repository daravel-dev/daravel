### Added

- `Migrator.rollback(migrations: 2)` takes back the last two migrations, whatever their batch.

### Upgrade notes

- SQLite: a migration that drops a column and adds one of the same name in one `Schema.table` gives an empty column, or its default, as PostgreSQL and MySQL do. Where the change rebuilt the table, the new column had the old values. Rename the column instead, or leave out the drop, to keep them.
- `.unique().change()` and `.index().change()` make the index that they made only on SQLite before (`unique()`) or nowhere (`index()`). A migration that has run stays as it is: where the column was to be unique, add `table.unique(['email'])` in a new migration. One that has not run yet, on a new database too, now fails when the rows it finds are not unique. An index on just that column, of any name, is left as it is and no second one is made.
- MySQL and MariaDB: `Schema.create` sends one `CREATE TABLE` with the indexes in it, where it sent one `CREATE INDEX` after it for each. The tables come out the same; a test that compares the statements of `MySqlSchemaGrammar.compileCreate` does not.
- `table.primary([...])` in `Schema.table` makes the key, and so does `.primary().change()` on PostgreSQL. Both were passed over without a word. A migration that has run stays as it is: to have the key, say it again in a new one. One that has not run yet, on a new database too, now fails when the table has another primary key or rows that are not unique.
- `dartisan migrate:rollback --step=N` takes back the last N migrations, as `php artisan migrate:rollback --step=N` does, and no longer the last N batches. Without `--step` it is still the last batch. A script that means batches runs the command once for each, or calls `Migrator.rollback(steps: N)`, which counts batches as before.

### Fixed

- SQLite: a `Schema.table` that drops every column a table has and adds new ones, `id()` among them, keeps the rows. It gave an empty table, and the migration was recorded as run. A table `WITHOUT ROWID`, whose rows nothing numbers, is refused as long as it has rows.
- SQLite: a migration that rebuilds a table takes `Ä` and `ä` for two columns, and for two tables, as SQLite does: only ASCII letters are the same in both cases. The values of one were written over those of the other, and dropping one dropped both.
- SQLite: `dropForeign()` drops the foreign key of the name it is given. A second key on the same column, whatever its name, went with it.
- SQLite: a migration that rebuilds a table and fails while it asks whether foreign keys are off turns them on again. The connection went on without them, and took rows that refer to nothing.
- SQLite: a migration that rebuilds a table inside a transaction finds the rows an `ON DELETE` action would take also where a temporary table has the name of the table they are in. They were deleted, or lost their key.
- `Migrator.fresh()` inside `Migrator.locked()` asks whether it still has the lock before it drops the tables, and ends with a `MigrationLockException` when not. A process whose lock connection had broken dropped the tables that the next one was making.
- `migrate:rollback` and `migrate:reset` that waited for a migration of a process that had lost the migration lock end with a `MigrationLockException` when that migration is newer than the one they are about to take back. They took back the older one and left the newer recorded on tables that were gone. Run the command again: it finds the last batch.
- `migrate:rollback` deletes the row of the migration it took back and no other. On MySQL and MariaDB, whose collation takes `create_A` and `create_a` for one name, the row of the other went too, and the next `migrate` ran it again.
- `table.string('email').unique().change()` makes the unique index on PostgreSQL, MySQL and MariaDB, as in Laravel. The migration ran without an error and the column took the same value twice. `.index().change()` makes its index on every database.
- MySQL and MariaDB: a migration with `Schema.createIfNotExists` that is cut off after the `CREATE TABLE` and runs again does not leave the table without its indexes. It passed over the table it found, and a unique index was missing for good. The indexes are part of the `CREATE TABLE` now, so a `Schema.create` that is refused for one of them leaves no table either.
- PostgreSQL: `renameColumn` of an `enumeration` column, and `Schema.rename` of its table, rename the `CHECK` with its values too. A later `enumeration(...).change()` did not find it under the old name and added its own beside it, so a new value was still refused with `23514`. A column or table renamed before keeps the old name of its check: `ALTER TABLE orders RENAME CONSTRAINT orders_state_check TO orders_status_check` in a migration before the change.
- The documentation of `table.uuid()` says that it makes an ordinary column, as Laravel's: the primary key is `table.uuid('id').primary()`. It called it a primary key, and a table made by it had none.
- `table.primary(['role_id', 'user_id'])` in `Schema.table` gives the table that primary key, as in Laravel. On every database the migration ran without an error and made none, so the same pair was taken twice. On PostgreSQL `.primary().change()` of a column did nothing either.
- PostgreSQL: `dropUnique()` drops the unique key of a table that Laravel made, which is a constraint there and not only an index. It was refused with `cannot drop index ... because constraint ... on table ... requires it`.
- `dartisan migrate:rollback --step=1` takes back one migration, as in Laravel. It took back the whole last batch: after a first `migrate`, every table of the application.
