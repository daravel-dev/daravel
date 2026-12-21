### Added

- `DB` and `DatabaseManager` now report transaction levels per connection. Like Laravel's `DB::transactionLevel()`, `transactionLevel()` counts the transaction that `refreshDatabase` opens for each test. `applicationTransactionLevel()` excludes that wrapper. Both methods accept `connection:`. The `inApplicationTransaction` getter checks only the default connection and excludes the wrapper (#532).
