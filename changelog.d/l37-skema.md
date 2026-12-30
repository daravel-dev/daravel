### Added

- `dartisan schema:diff` compares primary keys, unique keys, indexes (with the condition and the expressions, on SQLite as they are written, and the prefix lengths), foreign keys with their actions, and checks (not on SQLite, where a deferred foreign key is not told from another either), each by what it is and not by its name (#967): `SchemaDifferenceKind.missingKey` and `SchemaDifferenceKind.extraKey`. Its output and its help name what it does not look at, such as triggers and collations, also when it finds no difference.

### Upgrade notes

- `dartisan schema:diff` can exit 1 for a database it passed before: it now reports keys, indexes, foreign keys and checks that only one side has, and on PostgreSQL types that differ in their length. A `switch` over `SchemaDifferenceKind` has two more values to handle, `missingKey` and `extraKey`.

### Fixed

- `dartisan schema:diff` on SQLite compares a literal default as the value that the column takes from it, not as the text of the `CREATE TABLE` (#967): `draft` and `'draft'`, `0x10` and `16`, no default and `NULL`, and in an integer column Laravel's `'0'` and `0` are no difference any more, and `"null"` and `"NULL"`, two strings, are one. A string that a database reports without its quotes is shown with them, so the string `'none'` is told from `none`, no default.
- `dartisan schema:diff`, `Schema.getColumns` on SQLite and `migrate:fresh` take a table or a foreign key whatever its name (`old-users`), as another tool may have made it (#967). One such table in the database compared, or left in the one emptied, ended them with `Invalid SQL identifier`. `Schema.getColumns` of a table that SQLite does not have is empty for any name, as on the other databases.
- `dartisan schema:diff` ends when the snapshot of a SQLite database stands still: a lock that lets nothing be copied for 5 seconds is an error (exit 2), where the copy was tried again without end (#967). A large database is copied in steps, and Ctrl-C or `SIGTERM` ends the command between two of them, not only after the whole copy.
- `dartisan schema:diff` tells types that differ in a length or an element on PostgreSQL (`character varying(100)` and `character varying(255)`, `numeric(8,2)` and `numeric(10,2)`, `text[]` and `integer[]`), where it read `information_schema`'s `data_type` and saw no difference (#967). On SQLite, against a database that Laravel made, it said for every string and decimal column that `varchar` is not `VARCHAR(255)`: SQLite takes no notice of the length, and no more does the command, but for `tinyint(1)`. A primary key that looks like the rowid and is not (`INTEGER(8) PRIMARY KEY`, `INTEGER PRIMARY KEY DESC`, a table `WITHOUT ROWID`), so that SQLite does not number the rows, is told as a key of its own: `PRIMARY KEY (id) (not the rowid)`.
- `dartisan schema:diff` on PostgreSQL compares a literal default without a cast to the type of its column (#967): `'0'::smallint`, which the server makes of Laravel's `default '0'`, and `0` are one, and so are no default and `NULL`.
- `dartisan schema:diff` reads a PostgreSQL database that has `quote_all_identifiers` on as it reads one that has not.
- The guide says what a cutover does with the sequences of PostgreSQL, that `dartisan db:transfer` needs a role that owns them, and which numbers a failed transfer does not give back (#967).
