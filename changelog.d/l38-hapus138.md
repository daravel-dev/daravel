### Upgrade notes

- Breaking: on PostgreSQL `Schema.drop` and `Schema.dropIfExists` no longer add `CASCADE`. A table that a view or a foreign key of another table needs is refused with a `QueryException`, as in Laravel, and a rollback that meets one changes nothing, unless its migration says `withinTransaction => false`. Drop what needs the table first, or run `DROP TABLE ... CASCADE` as a statement of your own.
- Breaking: `update()` and `delete()` of a query with `whereRaw('')` as its only condition are refused (`UnsupportedError`). Leave the `whereRaw` out where every row is meant.

### Fixed

- On PostgreSQL a rollback, or any `Schema.drop` and `Schema.dropIfExists`, dropped the views that read the table and the foreign keys that refer to it as well, those of a Laravel application on the same database too, without a word.

- `cache:clear` and `Cache.flush()` of the `file` store delete the entries of the store only. They deleted everything in `CACHE_PATH` but the locks, so the files of others in that directory went too, and with `CACHE_PATH=` left empty in `.env` all of the application's directory.
- `db:backup --keep=N` counts and deletes the backups of its own database only: the files named as the new one is but for the date and the time. It counted every `*.sqlite` in the directory by name, so where several databases are backed up into one directory it deleted the backups of the others, or the one it had just made, and with `--output` beside the database it could delete the database itself. Files of an earlier name of the database stay now: delete them by hand.
- `migrate:fresh` on PostgreSQL drops all tables or none, but for one named `spatial_ref_sys`. It dropped one after the other, so a table that cannot be dropped ended it with those before it gone. That table of PostGIS was always such a one, and stays, as in Laravel.
- An `update()` or a `delete()` of a query whose only condition is an empty `whereRaw` (`whereRaw(conditions.join(' AND '))` without one of them) is an `UnsupportedError`, and nothing is written. It wrote or deleted every row; with Laravel it is an error of the database.
- A second `dartisan adopt` keeps the `.env.before-adopt` of the first, and writes the file it replaces to `.env.before-adopt-2`. It wrote over it, and with it over the `APP_KEY` that the application had before.
- The sweep of the `file` sessions deletes sessions only: the files named as one is, 40 letters and digits. It deleted every file in `SESSION_FILES` that was older than the session lifetime, so the files of others in that directory went too, and with `SESSION_FILES=` left empty in `.env` those at the top of the application's directory.
- `dartisan adopt` leaves an `.env` alone that has the settings already, and says so. It wrote the same text again.
