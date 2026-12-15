### Changed

- The SQLite driver builds each result map from the column names and cells, avoiding an intermediate row copy and a lookup per column.
