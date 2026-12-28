### Upgrade notes

- MySQL and MariaDB: a `BigInt` in a binding is sent as a number, no longer as text, when a `BIGINT` holds it, signed or not. Bind `'$number'` where text is meant: to compare it with a column of text or a JSON path, since MySQL rounds a text and a number to compare them (the largest number finds the one before it too); to store it as a text under a JSON path (`update({'data->ref': '$number'})`), where the number itself is now stored as a number; for a JSON column or `JSON_CONTAINS` on MySQL, which refuse a number (errors 3140 and 3146); and for the name of an `ENUM` or `SET` member, since a number is the place of a member in an `ENUM` and the bits of the members in a `SET`, and stores others without an error.

### Fixed

- MySQL and MariaDB: a `BigInt` in a binding went out as text, and a `BIT` takes a text for bytes: 5 was stored in a `BIT(64)` as 53, and 2^63 - 1 was refused. What is read from such a column can be written back now.
- MySQL and MariaDB: a `BIGINT UNSIGNED` from 2^63 up, which reads as a `BigInt`, is text in the JSON of a row, a model and a resource, as in Laravel: `"18446744073709551615"`. The answer failed with a `JsonUnsupportedObjectError`, and so did the `db_query` tool of `mcp:serve`.
