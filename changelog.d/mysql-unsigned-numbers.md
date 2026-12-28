### Upgrade notes

- MySQL and MariaDB: a `BigInt` from 2^63 to 2^64 - 1 in a binding is sent as an unsigned number, no longer as text, so that a `BIT(64)` takes what was read from one. To compare it with a column of text, bind `'$number'`.

### Fixed

- MySQL and MariaDB: a `BIGINT UNSIGNED` from 2^63 up, which reads as a `BigInt`, is text in the JSON of a row, a model and a resource, as in Laravel: `"18446744073709551615"`. The answer failed with a `JsonUnsupportedObjectError`, and so did the `db_query` tool of `mcp:serve`.
