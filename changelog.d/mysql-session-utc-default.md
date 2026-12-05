### Added

- `daravel_mysql`: `MySqlDriver.defaultSessionTimeZone` (`+00:00`), `sessionTimeZone` (the zone every connection of the pool sets: `DB_TIMEZONE`, or the default) and `timeZoneOption` (reads `DB_TIMEZONE`: missing, empty or blank is the default).

### Changed

- `daravel_mysql`: every connection sets its session time zone to `+00:00` when `DB_TIMEZONE` is not set (until now it followed the server), so a `TIMESTAMP` column holds the instant Daravel wrote whatever the time zone of the server. `DB_TIMEZONE` set to the zone the session had keeps that session (`SYSTEM` is the zone of the server's host), and an empty or blank `DB_TIMEZONE` is the default, not a zone named by an empty string. The warning when the pool opens is now for a session that an init command moved away from UTC.

### Upgrade notes

- MySQL and MariaDB on a server whose time zone is not UTC, with `DB_TIMEZONE` not set: the `TIMESTAMP` values written so far are stored off by the server's offset, and from this release new ones hold the real instant, so the old rows read back shifted, and a Laravel application on the same database whose connection has no `'timezone'` key reads the new rows shifted. Before upgrading, either set `DB_TIMEZONE` to what `SELECT @@session.time_zone` answers on a connection that sets no time zone (often `SYSTEM`), which keeps everything as it was, or correct the rows as "Session time zone" in the database guide describes. With `DB_TIMEZONE` set, or on a server at UTC, nothing changes.
