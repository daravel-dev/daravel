### Fixed

- `dartisan db:transfer` into MySQL or MariaDB keeps a row whose auto-increment id is 0, and refuses a value that its column cannot hold also where the connection is not strict (`DB_STRICT=false`). The server gave the row with the id 0 the next free number, and without strict mode it cut long texts and wrote 0 for a text in a column of numbers, and the command said that all rows were copied.
- `dartisan db:transfer` cuts the fraction of a second that a column of PostgreSQL has no digits for, as it does for MySQL. PostgreSQL rounds: `2024-12-31 23:59:59.9` arrived in a `TIMESTAMP(0)`, which `timestamps()` makes, as the first second of 2025.
