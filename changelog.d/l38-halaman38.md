### Changed

- A page of models costs less, from the rows of the driver to the JSON. `GET /api/chirps?page=2` (50 rows, each with its author) takes some 710,000 processor instructions on SQLite where it took 1,116,000, and half the memory; 780,000 instead of 1,142,000 on the native engine, 638,000 instead of 772,000 on PostgreSQL, and 636,000 instead of 821,000 on MySQL. A request for one bound model with its author on SQLite takes 109,000 where it took 199,000. The JSON is the same to the byte, and so are attributes, casts, dates and page URLs.
- On SQLite a `SELECT` that runs again stays prepared, at most 256 of them for each connection: it is compiled once, sees a changed table as a new statement does, and holds no lock and no snapshot between two runs.
