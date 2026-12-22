### Upgrade notes

- Breaking: PostgreSQL: a `daterange`, `tsrange` or `tstzrange` with the bound `infinity` or `-infinity` reads as its text (`[2024-01-01,infinity)`), where `package:postgres` 3.8.0 gave an `UndecodedBytes` and 3.7.2 failed the query. Code that decoded those bytes itself needs a change. A range that is open (`[2024-01-01,)`), empty or finite is a `DateRange` or `DateTimeRange` as before.
- Breaking: a date cast throws a `FormatException` for a text with a date from the year 275760 on (`300000-01-01`), which PostgreSQL can hold and a `DateTime` cannot. It read as null, also from a text column of another database.

### Fixed

- PostgreSQL: a date past September 275760, the last a `DateTime` holds, reads as PostgreSQL's text, alone, in an array and in a range. A `date` such as `5874897-01-01` silently read as the year 29356, and a later `timestamp` or `timestamptz` failed the query and closed the connection.
- PostgreSQL: a list such as `[DateTime, 'infinity']`, as an array column with an `infinity` reads, can be bound to a `date[]`, `timestamp[]` or `timestamptz[]`, and so can a list of the dates of rows. Both failed with "Converting object to an encodable object failed" or "Could not infer array type".
