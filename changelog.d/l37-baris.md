### Upgrade notes

- `dartisan db:transfer --truncate` stops, with no row changed, when emptying the target tables would delete or change rows of a table that is not copied (its foreign key says `ON DELETE CASCADE`, `SET NULL` or `SET DEFAULT`; SQLite and PostgreSQL), as with `--tables=users` and posts in the target: copy that table too, or empty it yourself.
- `dartisan db:transfer` refuses with exit code 64 a source and a target that are one database under two names: the same SQLite file by another path or link, `localhost` and `127.0.0.1`, or a port left out and the default one.

### Fixed

- `dartisan db:transfer --truncate --tables=…` no longer deletes rows of other tables of the target through their foreign keys without a word: it names these tables and stops.
- `dartisan db:transfer` knows its own database by another path, link or loopback address, instead of emptying the source.
- `dartisan db:transfer --chunk=0`, or a chunk that is no number, is a usage error before anything is touched; the target was migrated first and the command then ended with an error of Dart.
