### Fixed

- `Auth.jwtGuard().invalidate()` with `CACHE_STORE=database` revokes a token whose `exp` is later than 19 January 2038: its id is kept until 18 January 2038. Before, the time did not fit the `expiration` column of the cache table, so on MySQL and PostgreSQL the logout failed with an error and the token stayed valid.
