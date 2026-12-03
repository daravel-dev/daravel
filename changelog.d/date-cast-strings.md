### Fixed

- `Cast.dateTime`, `Cast.dateTimeFormat` and `Cast.date` write a date string in the column's format, as Laravel's `setAttribute` does, where they wrote the string as it was given: the ISO-8601 string `Model.toJson` gives (`2024-01-03T17:15:24.000000Z`), which MySQL and MariaDB in strict mode refuse (error 1292) and SQLite stored as text, is stored as `2024-01-03 17:15:24`, and `Cast.date` stores `2024-01-03`. A string with an offset is converted to UTC, as a `DateTime` is. Read are a date, or a date and a time, in ISO-8601 or SQL form, with an optional fraction and `Z` or `+hh:mm`.

### Upgrade notes

- A model attribute with a date cast that is given a date string now stores `Y-m-d H:i:s` (or `Y-m-d`) in UTC. A string that is not such a date, or names no real date (`tomorrow`, `2024-02-30`, `20240103`, a Unix timestamp as text), is written as before, as it is: the database refuses or stores it. Laravel keeps the time of a string with an offset as written; Daravel converts it to UTC. `ModelQuery.update(values)` does not apply casts, as in Laravel: validate the request, or update the model instance.
