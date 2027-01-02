### Upgrade notes

- Breaking: an `APP_ENV` that is empty or `null` is `production`, as one that is not set. It was an environment without a name, in which nothing that production refuses was refused. Write `APP_ENV=local` where you develop.
- Breaking: quotes around a whole value of the process environment are no part of it, as in Laravel. To keep them, write the value in quotes of the other kind as well.
- Breaking: these settings are their default when they are empty or `null`: `FILESYSTEM_LOCAL_ROOT`, `FILESYSTEM_PUBLIC_ROOT`, `FILESYSTEM_DISK`, `CACHE_PATH`, `CACHE_TABLE`, `CACHE_LOCK_TABLE`, `LOG_PATH`, `METRICS_PATH`, `APP_HOST`, `DB_HOST`, `DB_DATABASE`, `MAIL_HOST`, `MAIL_FROM_ADDRESS`, `AUTH_GUARD`, `AUTH_TOKEN_TABLE`, `JWT_SECRET` (then `APP_KEY`), `QUEUE_DEFAULT`, `QUEUE_TABLE`, `QUEUE_FAILED_TABLE` and `QUEUE_UNIQUE_LOCK_STORE`. An empty directory was that of the application: move the files, or write `.`. An empty `DB_DATABASE` was, on PostgreSQL, the database named as the user: write its name. Jobs that wait in a queue named `null`, with `QUEUE_DEFAULT=null`, need a worker with `--queue=null` once.
- Breaking: `SESSION_DRIVER`, `SESSION_FILES`, `SESSION_TABLE`, `SESSION_COOKIE`, `SESSION_PATH`, `REDIS_HOST`, `ACTIVITY_LOGGER_TABLE_NAME` and `MEDIA_DISK` are their default when they are empty or `null`. Sessions in files were kept in the application's directory with `SESSION_FILES=`: those users log in again.
- Breaking: a `DB_SEARCH_PATH` that is empty or `null` leaves the schema to `DB_SCHEMA`, where that is set; it was `public`. Remove `DB_SCHEMA` if `public` is meant.
- Breaking: a `REVERB_APP_SECRET` or `PUSHER_APP_SECRET` of `null` is no secret, where the text `null` was one. Write a real one.
- Breaking: `HORIZON_PATH`, `PULSE_PATH`, `LOG_VIEWER_PATH` and `API_DOCS_PATH` are their default when they are empty or `null`. An empty one was `/`: write `/` where that is meant.

### Fixed

- `APP_ENV=` left empty in `.env` is `production`. With `APP_DEBUG=true` the application started, and `migrate:fresh` ran.
- `APP_ENV="production"` handed over with its quotes, as `docker run --env-file` does, is `production`; so is every other value read without them.
- An empty directory, host, table or name in `.env` is the default one. Disks, cache and logs went to the application's own directory, `APP_HOST=` listened on an address of the network, and an empty table or guard failed at the first request. With `APP_PORT=` empty the `PORT` of the platform counts.
- `PUSHER_HOST=`, `PUSHER_SCHEME=` and `PUSHER_APP_CLUSTER=` left empty, the first as in the `.env.example` of Laravel 9 and 10, are their defaults; every broadcast failed. Servers with an empty `REVERB_SERVER_ID` have a name each again and pass events on to one another.
- An empty `SESSION_DRIVER`, `SESSION_FILES`, `SESSION_TABLE`, `SESSION_COOKIE`, `SESSION_PATH`, `REDIS_HOST`, `ACTIVITY_LOGGER_TABLE_NAME` or `MEDIA_DISK` is the default one. It failed at the first use, or kept the sessions in the application's directory.
- An empty `DB_CHARSET`, `DB_COLLATION` or `DB_ISOLATION_LEVEL` is not set. With the last one no query reached MySQL or MariaDB.
- An empty `HORIZON_PATH`, `PULSE_PATH`, `LOG_VIEWER_PATH` or `API_DOCS_PATH` is the default path. The page was served at `/`, in place of the application's own.
