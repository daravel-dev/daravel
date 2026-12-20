### Fixed

- `daravel_mysql`: `BINARY(n)` and `VARBINARY(n)` columns are read as bytes (`Uint8List`), as `BLOB` columns are and as Laravel's PDO returns them, with a binding and without one; they were decoded as UTF-8, so every byte that is not valid UTF-8 was lost (a UUID in `BINARY(16)` lost six of its sixteen bytes) and a value that happened to be valid UTF-8 arrived as text. The `List<int>` accessor that `dartisan model:sync` writes for these columns now holds the value instead of throwing. Expressions in MySQL's binary character set arrive as bytes too: `CAST(... AS BINARY)`, `UNHEX()`, `UUID_TO_BIN()`, `INET6_ATON()`, `CHAR()`, and so do `ENUM` and `SET` columns of `CHARACTER SET binary` (#522).
- `dartisan db:transfer` copies a binary column (`BLOB`, `BYTEA`, `BINARY`, `VARBINARY`) as bytes; it wrote a `Uint8List` it read as the JSON text of its numbers (`[11,154,...]`) (#522).

### Upgrade notes

- Breaking: on MySQL and MariaDB, a `BINARY(n)` or `VARBINARY(n)` column, an `ENUM` or `SET` column of `CHARACTER SET binary`, and an expression of the binary character set (`CAST(... AS BINARY)`, `UNHEX()`, `CHAR()`), is a `Uint8List` where it was a `String`. Code that read such a value as a `String` (`getAttr<String>`, `as String`, string comparison) must read bytes: `utf8.decode(bytes)` for text kept in a binary column, the bytes themselves for a binary UUID or hash; or select the text in SQL (`HEX(col)`, `BIN_TO_UUID(col)`, `CAST(col AS CHAR)`). No `dart fix` can tell a binary column from a text one, so none is offered (#522).
