### Changed

- On SQLite a `SELECT` that runs again stays prepared, at most 256 of them for each connection: it is compiled once, and again after a change of the schema. It sees a changed table as a new statement does, and holds no lock and no snapshot between two runs.
