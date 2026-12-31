### Upgrade notes

- `dartisan migrate:rollback` and `migrate:reset` leave `personal_access_tokens` in place while it has rows, or while the table `migrations` holds another migration that makes it, by its name, such as the one of `php artisan install:api`. They dropped it, and with it the logins of everybody, also those of a Laravel application on the same database. The output has the statement that drops the table. The migration itself is no longer recorded after that; the next `dartisan migrate` keeps the table and records it again, so run it before a `php artisan migrate` of Laravel 10 or older, whose migration has the same name.
- `dartisan migrate` says on stderr which columns a table lacks that it found and kept, with the statement that adds them, at each run until they are there. Its exit code stays 0.

- `dartisan migrate:rollback` and `migrate:reset` leave `features` in place in the same way, while it has rows or while a migration of Pennant's under another date is recorded.

### Fixed

- `daravel_permission`: `dartisan migrate` says on stderr when `PERMISSION_TEAMS` is on and the tables that Laravel made have no team column, and names `AddPermissionTeamFields`, which adds it. `CreatePermissionTables` was recorded as done without a word, and each look at a role ended in an SQL error. The same for tables without `model_id`, where Laravel's `model_morph_key` gives that column another name.
- `queue:failed`, `queue:retry` and Horizon read a `failed_jobs` with a row whose `uuid` is NULL, which Laravel's driver `database` of failed jobs (`queue.failed.driver`) writes, and the rows from before the column was added have: one such row ended the whole list with a type error. Such a job is named by its row id (`queue:retry 12`).
- The migration `CreateFeaturesTable` keeps a `features` that is there. Since Laravel 11 Pennant publishes its migration under the date of that day, and `dartisan migrate` stopped at a table that exists.
- The migration `CreatePersonalAccessTokensTable` keeps a `personal_access_tokens` that is there. Since Laravel 11 `php artisan install:api` gives Sanctum's migration the date of that day, so it did not count as done here, and `dartisan migrate` stopped at a table that exists.
- A `personal_access_tokens` made by Sanctum 2, without `expires_at`, is named at `dartisan migrate`. The first `Auth.issueToken` failed with an SQL error.
- So is a `failed_jobs` of Laravel 7 or older (`uuid`), an `activity_log` of Spatie's 3.x (`event`, `batch_uuid`) or 5.x (`batch_uuid`), and a `media` of Spatie's 8.x or older (`generated_conversions`, and up to 7.x `uuid` and `conversions_disk`). Their migrations were recorded as done without a word, and the first failed job, activity or file met an SQL error.
