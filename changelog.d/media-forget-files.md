### Fixed

- `daravel_medialibrary`: when a transaction that added a media rolls back, its files are deleted without a transaction and a connection held meanwhile, except on SQLite. On a slow disk such as S3, many rollbacks at once could use up the connection pool. On SQLite, which gives the number of a rolled back row again, the transaction stays, and is not given up as idle while the files are deleted: a media added beside it could get that number and lose its file.
