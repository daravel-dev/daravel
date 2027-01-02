### Upgrade notes

- Breaking: an `APP_ENV` that is empty or `null` is `production`, as one that is not set. It was an environment without a name, in which nothing that production refuses was refused: with `APP_DEBUG=true` the application started, and `migrate:fresh` ran. Write `APP_ENV=local` where you develop.
- Breaking: quotes around a whole value of the process environment are no part of it, as in Laravel. `APP_ENV="production"`, as `docker run --env-file` hands it over, was not `production`. To keep them, write the value in quotes of the other kind as well.
- Breaking: these settings are their default when they are empty or `null`: `FILESYSTEM_LOCAL_ROOT`, `FILESYSTEM_PUBLIC_ROOT`, `FILESYSTEM_DISK`, `CACHE_PATH`, `CACHE_TABLE`, `CACHE_LOCK_TABLE`, `LOG_PATH`, `METRICS_PATH`, `APP_HOST`, `DB_HOST`, `DB_DATABASE`, `MAIL_HOST`, `MAIL_FROM_ADDRESS`, `AUTH_GUARD`, `AUTH_TOKEN_TABLE`, `JWT_SECRET` (then `APP_KEY`), `QUEUE_DEFAULT`, `QUEUE_TABLE`, `QUEUE_FAILED_TABLE` and `QUEUE_UNIQUE_LOCK_STORE`. An empty directory was that of the application: move the files, or write `.`. An empty `DB_DATABASE` was, on PostgreSQL, the database named as the user: write its name. An empty `APP_HOST` listened on an address of the network, and an empty table or guard failed at the first request. Jobs that wait in a queue named `null`, with `QUEUE_DEFAULT=null`, need a worker with `--queue=null` once.
- Breaking: `SESSION_DRIVER`, `SESSION_FILES`, `SESSION_TABLE`, `SESSION_COOKIE`, `SESSION_PATH`, `REDIS_HOST`, `ACTIVITY_LOGGER_TABLE_NAME` and `MEDIA_DISK` are their default when they are empty or `null`. Sessions in files were kept in the application's directory with `SESSION_FILES=`: those users log in again. The others failed at the first use.
- Breaking: a `DB_SEARCH_PATH` that is empty or `null` leaves the schema to `DB_SCHEMA`, where that is set. An empty one was `public`, and `null` a schema of that name. Remove `DB_SCHEMA` if `public` is meant.
- Breaking: a `REVERB_APP_SECRET` or `PUSHER_APP_SECRET` of `null` is no secret, where the text `null` was one. Write a real one.
- Breaking: `HORIZON_PATH`, `PULSE_PATH`, `LOG_VIEWER_PATH` and `API_DOCS_PATH` are their default when they are empty or `null`. An empty one was `/`, in place of the application's own page: write `/` where that is meant.

### Fixed

- With `APP_PORT=` left empty the `PORT` of the platform counts.
- `PUSHER_HOST=`, `PUSHER_SCHEME=` and `PUSHER_APP_CLUSTER=` left empty, the first as in the `.env.example` of Laravel 9 and 10, are their defaults; every broadcast failed. Servers with an empty `REVERB_SERVER_ID` have a name each again and pass events on to one another.
- An empty `DB_CHARSET`, `DB_COLLATION` or `DB_ISOLATION_LEVEL` is not set. With the last one no query reached MySQL or MariaDB.
