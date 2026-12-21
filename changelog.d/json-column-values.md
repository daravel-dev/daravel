### Fixed

- SQLite: a `Map` or `List` the query builder writes (`insert`, `update`, `upsert`, a binding) is stored as JSON, as on MySQL and MariaDB. A `Map` was refused with an error that named neither the column nor the query, and a `List<int>` became a BLOB that `json_extract`, `whereJsonContains` and the `json` cast could not read, so the same line behaved differently in SQLite tests and on MySQL in production. A `Map` is now JSON on every driver; a `List` is a JSON array on SQLite, MySQL and MariaDB and stays an array on PostgreSQL, which has array columns (#531).

### Upgrade notes

- Breaking: on SQLite, a `List<int>` that is not a `Uint8List` is stored as JSON text (`[1,2,3]`), no longer as a BLOB. Pass bytes as a `Uint8List` (`Uint8List.fromList(list)`), as MySQL and MariaDB already required.
