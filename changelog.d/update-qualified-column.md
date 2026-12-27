### Fixed

- `update({'users.email': ...})` and `increment('users.votes')` write the column on PostgreSQL and SQLite too, as Laravel does: a column may be named with its table, or the alias of that, also with a JSON path after it. The database refused the statement.
- `update({'posts.updated_at': ...})` of a model query keeps the time given. The current time was written over it on MySQL and MariaDB, where the column was named twice.
