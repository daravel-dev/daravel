### Upgrade notes

- Breaking: PostgreSQL: a `daterange`, `tsrange` or `tstzrange` with the bound `infinity` or `-infinity` reads as its text (`[2024-01-01,infinity)`), where `package:postgres` 3.8.0 gave an `UndecodedBytes` and 3.7.2 failed the query. Code that decoded those bytes itself needs a change. A range that is open (`[2024-01-01,)`), empty or finite is a `DateRange` or `DateTimeRange` as before.

### Fixed

- PostgreSQL: a date past September 275760, the last a `DateTime` holds, reads as PostgreSQL's text, alone, in an array and in a range. A `date` such as `5874897-01-01` silently read as the year 29356, and a later `timestamp` or `timestamptz` failed the query and closed the connection. A date cast (`Cast.dateTime`, `Cast.date` and the others) throws a `FormatException` for such a text, as for `infinity`.
