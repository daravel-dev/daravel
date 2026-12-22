### Fixed

- `Auth.jwtGuard().invalidate()` with `CACHE_STORE=database` revokes a token whose `exp` is later than 19 January 2038: its id is kept until 18 January 2038, 00:00 UTC. So is the id of a token whose `exp` is on 18 or 19 January 2038, which was kept until its `exp` before. From that day on, revoking a token with a later `exp` fails on MySQL and PostgreSQL as before. Before, the time did not fit the `expiration` column of the cache table, so on MySQL and PostgreSQL the logout failed with an error.
