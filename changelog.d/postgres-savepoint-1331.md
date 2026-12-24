### Fixed

- PostgreSQL: a `DB.transaction` inside another fails again when its savepoint is gone, because SQL of the application had ended the transaction and begun another, or had gone back to or released an older savepoint. Its caller was told success, also when its rows were not saved, and its `DB.afterCommit` callbacks ran. Since 1.33.0; `DB_PGSQL_CLIENT=package` was not affected.
- PostgreSQL: a transaction whose connection was closed before its `COMMIT` was sent, since the cancel of a statement before it did not get through, fails with that reason and not with an `UnknownCommitException`: nothing of it was saved. Since 1.33.0; `DB_PGSQL_CLIENT=package` was not affected.
