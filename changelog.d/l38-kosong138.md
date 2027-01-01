### Upgrade notes

- Breaking: an `APP_ENV` that is empty or `null` is `production`, as one that is not set. It was an environment without a name, in which nothing that production refuses was refused. Write `APP_ENV=local` where you develop.
- Breaking: quotes around a whole value of the process environment are no part of it, as in Laravel. To keep them, write the value in quotes of the other kind as well.

### Fixed

- `APP_ENV=` left empty in `.env` is `production`. With `APP_DEBUG=true` the application started, and `migrate:fresh` ran.
- `APP_ENV="production"` handed over with its quotes, as `docker run --env-file` does, is `production`; so is every other value read without them.
