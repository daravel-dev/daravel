### Fixed

- `cache:clear` and `Cache.flush()` of the `file` store delete the entries of the store only. They deleted everything in `CACHE_PATH` but the locks, so the files of others in that directory went too, and with `CACHE_PATH=` left empty in `.env` all of the application's directory.
- `db:backup --keep=N` counts and deletes the backups of its own database only: the files named as the new one is but for the digits of the time. It counted every `*.sqlite` in the directory by name, so where several databases are backed up into one directory it deleted the backups of the others, or the one it had just made, and with `--output` beside the database it could delete the database itself. Files of an earlier name of the database stay now: delete them by hand.
