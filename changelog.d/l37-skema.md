### Fixed

- `dartisan schema:diff` on SQLite compares a literal default as the value that the column takes from it, not as the text of the `CREATE TABLE` (#967): `draft` and `'draft'`, `0x10` and `16`, no default and `NULL`, and in an integer column Laravel's `'0'` and `0` are no difference any more, and `"null"` and `"NULL"`, two strings, are one. A string that a database reports without its quotes is shown with them, so the string `'none'` is told from `none`, no default.
