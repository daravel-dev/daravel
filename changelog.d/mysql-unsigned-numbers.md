### Upgrade notes

- MySQL and MariaDB: a `BigInt` in a binding is sent as a number, no longer as text, when a `BIGINT` holds it, signed or not. To compare one with a column of text, bind `'$number'`.

### Fixed

- MySQL and MariaDB: a `BigInt` in a binding went out as text, and a `BIT` takes a text for bytes: 5 was stored in a `BIT(64)` as 53, and 2^63 - 1 was refused. What is read from such a column can be written back now.
- MySQL and MariaDB: a `BIGINT UNSIGNED` from 2^63 up, which reads as a `BigInt`, is text in the JSON of a row, a model and a resource, as in Laravel: `"18446744073709551615"`. The answer failed with a `JsonUnsupportedObjectError`, and so did the `db_query` tool of `mcp:serve`.
