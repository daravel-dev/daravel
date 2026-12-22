### Upgrade notes

- A personal access token whose `expires_at` holds something that is no date, or PostgreSQL's `-infinity`, counts as expired. It read as a token that never expires. `NULL` and `infinity` still mean never. With a lifetime for every token (`AUTH_TOKEN_EXPIRATION`), the same goes for `created_at`. Such a date is in the year 1 in `PersonalAccessToken`, where it was null. On MySQL and MariaDB this includes the zero date (`0000-00-00 00:00:00`); the guard names both columns in its query there, so the table needs them, as Sanctum 3 and newer create it.

### Fixed

- An unreadable expiry counts as expired: the `expires_at` of a personal access token, its `created_at` when tokens have a lifetime, and the `last_activity` of a session in the `database` driver.
