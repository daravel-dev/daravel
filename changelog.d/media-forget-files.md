### Fixed

- `daravel_medialibrary`: the files of a media whose transaction rolled back are deleted without a transaction of their own, except on SQLite. That transaction held a connection while a slow disk such as S3 worked, and many rollbacks at once could use up the pool. After a nested transaction, the one around it still keeps its connection until the files are gone.
