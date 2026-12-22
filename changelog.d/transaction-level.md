### Added

- `DB.transactionLevel()` and `DatabaseManager.transactionLevel()` (Laravel's `DB::transactionLevel()`): how many transaction levels are open, the transaction `refreshDatabase` runs each test in included, as in Laravel. `DB.applicationTransactionLevel()` and `DB.inApplicationTransaction` leave that transaction out: 0 and false in a test body, so a guard for code that must own its transaction (not become a savepoint of a caller's) holds in tests as in production. Each takes `connection:`; outside `rollbackAfter` both levels are the same (#532).
