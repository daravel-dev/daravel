### Upgrade notes

- Breaking: a date cast (`Cast.dateTime`, `Cast.date`, `Cast.dateTimeFormat`, `Cast.dateTimeIn`, `Cast.dateIn`) now throws a `FormatException` for the text `infinity` and `-infinity`, as Carbon does in Laravel, when the attribute is read and in `toJson` of the model. A PostgreSQL `timestamp` or `timestamptz` column can hold them, a text column of any database too; they read as null before. `daravel_activitylog` logs the text, where it logged null. Where null is what the application wants for `infinity`, cast the column with `Cast.custom<Object>(get: (raw) => raw == 'infinity' ? null : Cast.dateTime.get(raw), set: Cast.dateTime.set)`, with the column's own cast in place of `Cast.dateTime`. Such a cast has no `toJson` format of its own, and writes a date again when it is set to the same instant.

### Fixed

- PostgreSQL: `infinity` and `-infinity` in a `date`, `timestamp` or `timestamptz` column reach a row as that text, as with Laravel's PDO. A `timestamp` gave `255.255.255.255/255` or `0.0.0.0/0`, and a `date` failed the whole query with "Invalid internet address".
- PostgreSQL: `infinity` and `-infinity` inside a `date[]`, `timestamp[]` or `timestamptz[]` are that text beside the array's `DateTime`s. A `date[]` gave a wrong date (in the year 36070), and the other two failed the query and closed the connection.
