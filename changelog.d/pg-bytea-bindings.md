### Fixed

- On PostgreSQL, a `Uint8List` binding is now always sent as a `bytea`. It was sent as `\x...` text, which the server reads as bytes only where a column gives the type: in `SELECT ?`, `length(?)` or `encode(?, 'hex')` it got that text. A `bytea` column still reads as a `Uint8List`. A plain `List<int>` stays an array, as `int[]` columns and `= ANY(?)` need, so bound to a `bytea` column it is stored as the text `{1,2,200}`. The database guide's new "Binary columns" section says to bind bytes as a `Uint8List`.
