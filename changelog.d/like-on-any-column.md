### Fixed

- `where('id', 'like', '12%')`, `whereLike()` and what is made of them work on PostgreSQL on a column that is no text: a number, a date, a `uuid`, an enum type. The text of the column is compared (`"id"::text LIKE $1`), as Laravel writes it; the database refused the statement. An index that served such a search on a text column serves it still.

### Upgrade notes

- On PostgreSQL `where(column, 'like', ...)` compares the text of the column. Nothing changes for `text` and `varchar`. A `citext` column is compared with its case, as in Laravel: use `whereLike()` or `'ilike'` to ignore it. A `char(n)` column is compared without the spaces that fill it.
