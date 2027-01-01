### Upgrade notes

- Breaking: an `APP_ENV` that is empty or `null` is `production`, as one that is not set. It was an environment without a name, in which nothing that production refuses was refused. Write `APP_ENV=local` where you develop.

### Fixed

- `APP_ENV=` left empty in `.env` is `production`. With `APP_DEBUG=true` the application started, and `migrate:fresh` ran.
