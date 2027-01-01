### Fixed

- `cache:clear` and `Cache.flush()` of the `file` store delete the entries of the store only. They deleted everything in `CACHE_PATH` but the locks, so the files of others in that directory went too, and with `CACHE_PATH=` left empty in `.env` all of the application's directory.
