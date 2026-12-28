### Upgrade notes

- Breaking: on MySQL and MariaDB a `BIT` column reads as the number that its bits make, as in Laravel, and no longer as a list of bytes: `row['flags']` in place of `row['flags'][0]`. An expression over one, `MAX(flags)` or `COALESCE(flags, other)`, reads as its number too, also where the server sends the digits of it, which PHP takes for bits. The guide names the few that need a `+ 0`. A `BIT(64)` above 2^63 - 1 is a `BigInt`, as a `BIGINT UNSIGNED` is. `dartisan model:sync` writes an `int` accessor for such a column: run it again for its model. Bytes are still accepted in a write.

### Fixed

- MySQL and MariaDB: the `boolean` cast of a `BIT(1)` gave its bytes and not `true` or `false`.
- MySQL and MariaDB: a `DATETIME`, `TIMESTAMP` or `TIME` that keeps digits of the second reads with as many digits as its column has, as in Laravel: `2026-02-28 13:14:15.120` of a `DATETIME(3)`. A query with a binding gave six, and none where they were zero; a query without one gave those of the column.
