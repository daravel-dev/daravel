### Added

- `Migration.withinTransaction`, Laravel's `$withinTransaction`: true by default; a migration that overrides it with false runs `up` or `down` and its `migrations` row without a transaction. (#739)

### Upgrade notes

- On SQLite, a table rebuild inside a transaction (every migration runs in one by default) now fails with a `StateError` and changes nothing when another table references the rebuilt one with `ON DELETE CASCADE`, `SET NULL` or `SET DEFAULT` and has rows with a key; before, it deleted or cleared those rows. Override `bool get withinTransaction => false` in such a migration. A test of `daravel_test`'s `refreshDatabase` (`db.test`) runs inside a transaction too: one that rebuilds such a parent table while its children have rows now gets the `StateError`, where it used to pass while those rows were lost; delete the child rows first, or write that test with `test` and `migrateFresh()`, which wraps no transaction. A rebuild outside a transaction now fails when `PRAGMA foreign_key_check` of the rebuilt table, or of a table that references it, reports a violation that was not there before. (#739)
- New public name in `package:daravel` (and `package:daravel/database.dart`): the getter `Migration.withinTransaction`; no new top-level name. A class that `extends Migration` and already declares a `withinTransaction` member of another type no longer compiles, and one that declares a `bool withinTransaction` returning false now runs without a transaction. A class that `implements Migration` must now implement `withinTransaction` as well (`bool get withinTransaction => true` keeps the transaction). (#739)

### Fixed

- A SQLite table rebuild (a `change()`, a new unique column or foreign key, and the other changes `ALTER TABLE` cannot make) with foreign keys on, which is the default, deleted the rows of every table that references the rebuilt one with `ON DELETE CASCADE`, and set the keys of those with `ON DELETE SET NULL` to null: the rebuild drops the old table, `DROP TABLE` deletes its rows first, and `PRAGMA defer_foreign_keys` defers the checks but not the actions. The rebuild now turns foreign keys off before it starts and on again after, as SQLite's ALTER TABLE page describes, and keeps the result only when `PRAGMA foreign_key_check` of the rebuilt table and of the tables that reference it reports no new violation. (#739)
