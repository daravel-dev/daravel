### Fixed

- `Model.toJson` writes `created_at`, `updated_at` and `deleted_at` without a cast as ISO-8601 on SQLite, MySQL and MariaDB as well, as on PostgreSQL and in Laravel. A model just created gave `2024-01-02T10:20:30.000000Z`, and the same one read back the driver's text `2024-01-02 10:20:30`.

### Upgrade notes

- Breaking: on SQLite, MySQL and MariaDB the JSON of a model read from the database has ISO-8601 timestamps also when they have no cast. A client that parses `2024-01-02 10:20:30` needs the change, or give the columns `Cast.dateTimeFormat('Y-m-d H:i:s')`.
