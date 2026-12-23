### Changed

- The guide says what holds in five places where following it could go wrong. `SESSION_DRIVER` is `database` by default, not `file`. On PostgreSQL, `DB_SSLROOTCERT` without `DB_SSLMODE` leaves the connection without TLS. `DARAVEL_NATIVE_CRYPT=false` counts only in the environment of the process, not in `.env`. A rule string with a typo is an error at the first request that reaches it, not at boot. `Role.findOrCreate` without a team set makes a global role and does not throw.
