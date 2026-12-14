### Changed

- `parseDateTime`, which `Cast.dateTime`, `Cast.date`, `Cast.dateTimeFormat`, personal access tokens, failed jobs and database notifications read their dates with, reads the forms databases and `Model.toJson` write (`Y-m-d`, and `Y-m-d H:i:s` or `Y-m-dTH:i:s` with an optional fraction and `Z`) digit by digit, and reads the other forms without building a local `DateTime`. The local `DateTime` asked the C library for the machine's zone, which on Linux with `TZ` unset checked `/etc/localtime` with a system call for every date: reading a million SQL date strings in an AOT build took about 10 µs per date before and takes about 80 ns now (about 1.4 µs before with `TZ=UTC`). (#748)

### Upgrade notes

- Text without a zone read by `parseDateTime` and the date casts no longer depends on the zone of the machine. Under a `TZ` with daylight saving time, a wall-clock time in the hour the clocks skip now reads as written, in UTC, where it read an hour later. `DatabaseNotification.createdAt` and `readAt` read ISO-8601 text without a zone as UTC rather than in the machine's zone, and text that read as null there (an offset after the SQL form, a date alone) now reads as a date. (#748)

### Fixed

- `parseDateTime` read text without a zone through a local `DateTime`, so the machine's zone could move it: under `TZ=America/New_York`, `2026-03-08 02:30:00` read as 03:30 UTC, and under `TZ=America/Sao_Paulo` the date `2018-11-04` read as 01:00 UTC. Such text is now read as written, in UTC, as the doc comment says. A date written `yyyy-MMdd` (`2024-1201`) is no longer taken for a date with an offset and moved by the machine's offset, and a year far past the range of `DateTime` (`+999999-01-01`) reads as null, not as a date of another year. (#748)
- `DatabaseNotification` read ISO-8601 dates without a zone (`2026-10-26T08:00:00`) in the machine's zone; they are now UTC, as the framework writes them. (#748)
