### Changed

- `paginate()` and `paginateJson()`, of a query and of a model, leave out `COUNT(*)` where the page already tells the total: the first page is read first, and one that is not full (an empty one included) is every row there is. Such a page is one round trip to the database shorter. A full first page runs the same two statements as before, the rows first; a later page, and a query with `groupBy`, `having`, raw SQL in the selection or the order, or a row lock, still counts first. The JSON is the same.

### Upgrade notes

- Breaking: a first page of `paginate()` that is not full runs one query less, and a full one runs its `SELECT` before its `COUNT(*)`: a test that expects an exact number or order of queries (`DB.withQueryCount`, `DatabaseManager.captureQueries`, `DB.listen`) needs the new one, and so does a fake database driver that answers statements in order. A first page without rows now runs the `SELECT`, where only the count ran, so an error in its columns or its order shows on an empty table too. Where PostgreSQL misjudges a filter on a large table and walks the order's index to find its rows, such an empty page takes as long as one with a few rows took before (measured on 1 000 000 rows with two correlated conditions: 200 ms, where the count alone took 15 ms): an index on the filter's columns and then the order's makes both take under a millisecond.
