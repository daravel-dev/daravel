### Changed

- SQLite: a table rebuild (`change()`, a new unique column or foreign key, `dropForeign`, ...) writes the new table from the text of the old `CREATE TABLE` with only the changed parts replaced, and creates indexes and triggers again from their own SQL. It keeps what it used to lose without a word: `CHECK`s (the values of an `enumeration` column among them), `COLLATE`, conflict clauses, composite primary keys (the rebuild failed on them), the primary key of a column that is changed, the names and `DEFERRABLE` of foreign keys, `STRICT`, `WITHOUT ROWID`, triggers, the rowids of a table without an integer key and the `AUTOINCREMENT` counter, so ids of deleted rows are not given out again. Laravel 13 loses most of these too (#983).

### Upgrade notes

- Breaking: SQLite: a migration that creates a trigger again after a change that rebuilds its table now fails with "trigger already exists", since the rebuild keeps it. Take that statement out, or put `DROP TRIGGER IF EXISTS` before it.
- Breaking: SQLite: a rebuild that drops a column which an index reads in its `WHERE` or an expression, or which a trigger or a view reads, fails and names the object, and so does one that drops a column of a composite primary key. `ALTER TABLE ... DROP COLUMN` already refused these. Before, the view or trigger was left broken, or was gone. Drop the object before the change and create it again after it.
- Breaking: SQLite: a table that an earlier version rebuilt has already lost its `CHECK`s, triggers and the `WHERE` of its partial indexes, and an upgrade does not bring them back: compare `sqlite_master` with your migrations. A database migrated from nothing with this version has them, so a test that inserted a value outside an `enumeration` can fail now.
- Breaking: SQLite: a `renameColumn` in the same change as a rebuild is made by SQLite itself (3.25 or newer), which also renames the column in triggers, views and the foreign keys of other tables, and refuses it when a view or trigger would break.

### Fixed

- SQLite: a table rebuild no longer drops the `WHERE` of partial indexes, which turned a unique index over some rows into one over all rows, so that the migration failed or valid rows were refused afterwards; and it no longer fails on a table with an expression index. `DESC` and `COLLATE` in an index are kept as well (#983).
- SQLite: a table rebuild works on tables, columns and indexes whose names need quotes, beside tables with such names, and on a foreign key written as `REFERENCES parent` without a column.
- SQLite: a row is never dropped by an `ON CONFLICT REPLACE` or `IGNORE` of the table while a rebuild copies the rows, and an error after which SQLite has rolled the whole transaction back itself is reported as it is, instead of as "no such savepoint".
- SQLite: a foreign key that was already broken before a rebuild no longer counts as newly broken when the change drops or adds another foreign key of the table.
