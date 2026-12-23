### Fixed

- SQLite: an `update` or `delete` with a limit, an offset or a join on a table that has a column named `_rowid_` writes the rows it picked. It took that column for the address of the row, and wrote every row with the same value in it. A table with columns of all three names of the address (`_rowid_`, `rowid`, `oid`) is refused with an `UnsupportedError`.
- An `update` or `delete` with a limit refuses an order by the number of a selected column in every form (`1 /* name */ desc`, `(1)`, `+1`), as it did for `1 desc`: the write has no such column, and took other rows.
