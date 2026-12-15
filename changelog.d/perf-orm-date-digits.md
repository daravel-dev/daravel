### Changed

- `Model.toJson` copies the digits of SQL date and timestamp strings into the JSON date while validating them. This reduces the work per date for models read from SQLite, MySQL and MariaDB and preserves the existing date formats.
