### Fixed

- JWT denylist with `CACHE_STORE=database`: `Auth.jwtGuard().invalidate()` takes token ids of any length and any characters, and a second revocation never ends an earlier one sooner. A revocation is two rows in the `cache` table now, so that servers of the release before see it during a deployment (not on PostgreSQL, MySQL and MariaDB for an id that has more than 255 characters with its prefix).
