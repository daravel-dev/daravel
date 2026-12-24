### Changed

- Database: the SQL of a `SELECT` is made once for queries that are built the same way (the same table, columns, conditions, order and number of values in a `whereIn`), and found again for the next with other values. Reading models with their relations, `paginate()`, `count()` and `exists()` cost less CPU. The SQL and the bindings are the same. At most 1,024 texts are kept in each isolate, none longer than 4,000 characters and none with a raw expression.
