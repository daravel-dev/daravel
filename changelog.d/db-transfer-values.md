### Fixed

- `dartisan db:transfer` from PostgreSQL copies what the source holds. A JSON document that is a single text arrived without its quotes, a JSON `null` as `NULL`, `true` as `1`, and a number with more digits than a double holds was rounded; the fraction of a second was left out on SQLite and MySQL. A table with a `time`, an `interval`, a `bit`, a range or a type made with `CREATE TYPE` stopped the transfer, and so did a list (`int[]`) to another PostgreSQL. MySQL and MariaDB get as many digits of a second as the column has, cut and not rounded.
