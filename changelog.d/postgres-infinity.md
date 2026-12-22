### Upgrade notes

- Breaking: on PostgreSQL, a date cast (`Cast.dateTime`, `Cast.date`, `Cast.dateTimeFormat`, `Cast.dateTimeIn`, `Cast.dateIn`) of a `timestamp` or `timestamptz` column that holds `infinity` or `-infinity` now throws a `FormatException`, as Carbon does in Laravel, when the attribute is read and in `toJson` of the model. It read as null before. Where null is what the application wants, cast the column with `Cast.custom<DateTime>(get: parseDateTime, set: (value) => value)`.

### Fixed

- PostgreSQL: `infinity` and `-infinity` in a `date`, `timestamp` or `timestamptz` column reach a row as that text, as with Laravel's PDO. A `timestamp` gave `255.255.255.255/255` or `0.0.0.0/0`, and a `date` failed the whole query with "Invalid internet address".
- PostgreSQL: `infinity` and `-infinity` inside a `date[]`, `timestamp[]` or `timestamptz[]` are that text beside the array's `DateTime`s. A `date[]` gave a wrong date (in the year 36070), and the other two failed the query and closed the connection.
