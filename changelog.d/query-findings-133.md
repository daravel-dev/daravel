### Added

- `QueryBuilder.chunkById(alias:)`: the name the paging column has in the rows, for `select(['posts.id as post_id'])` with `column: 'posts.id'`, as in Laravel.

### Fixed

- `chunkById()` on a query that does not select its column, or whose last row holds `NULL` there, ends with a `StateError` that names the column, as in Laravel. It gave the callback the first page again and again, for ever.
- `where('deleted_at', 'IS', null)` and `'IS NOT'` compile to `IS NULL` and `IS NOT NULL`. They bound the null, which MySQL and MariaDB refuse as a syntax error.
- `insertGetId(row, idColumn: ...)` on SQLite returns what the row holds in that column, as on PostgreSQL: a text key, a default. It returned the number of the row. The column may be named with the table or its alias, as in `table('items as i')` with `idColumn: 'i.token'`, on every database.
- `updateOrInsert()`, and `insertGetId()` where it has to wait, write what the maps, lists and bytes in the row held at the call. A change that the caller made to one of them right after the call was written too.
- `upsert([], ...)` returns 0 and `attach([])` does nothing, both without a query, as in Laravel. They threw.
- A raw fragment with a `?` in a string, a quoted name or a comment and too many bindings is an `ArgumentError` that says how many placeholders it has on SQLite, MySQL and MariaDB too. `orderByRaw` with such a `?` gives each expression its own bindings.
- An update, increment or delete with a limit, an offset or a join that a `DB.transaction` body does not await is part of the transaction on PostgreSQL too, as on the other databases. It rolled the transaction back with "Await every DB.transaction inside DB.transaction".

### Upgrade notes

- Breaking: `chunkById()` throws a `StateError` after a page whose rows do not have the paging column, also when that page is the last one: a query over a table small enough for one page worked without it. Select the column, or pass `alias:` when it is selected under another name.
- Breaking: on SQLite, `insertGetId` and a new model with an auto-increment key take the key from the row, in the column `idColumn` (`id` unless given) or the model's primary key. It was always the number of the row. Nothing changes when that column is the `INTEGER PRIMARY KEY` (`table.id()`). When the table's `INTEGER PRIMARY KEY` has another name, that key is still returned, but each insert takes two queries more: name the column with `idColumn:`. A key of a table `WITHOUT ROWID`, or one declared `INTEGER PRIMARY KEY DESC`, is not the number of the row: name it too. When the column exists and is no `INTEGER PRIMARY KEY`, the result is its value in the row, null when it got none, and a new model then keeps no key. When the table has neither, the insert is refused with a `QueryException` (`no such column`): use `insert` there.
