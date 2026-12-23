### Fixed

- `update`, `increment`, `decrement`, `delete`, `forceDelete` and `restore` of a model query write the rows of the query as it was when they were called. A condition added to the same query object before the write ran (a write that is not awaited at once, or one whose bulk write guard awaits) was part of it.
- `updateOrInsert`, and `firstOrNew`, `firstOrCreate`, `createOrFirst` and `updateOrCreate` of a model query, after an `orWhere`: the row found meets the query's conditions and the given attributes. `where('a', 1).orWhere('b', 2).updateOrInsert({'email': 'x'}, …)` read `a = 1 OR (b = 2 AND email = 'x')`, as Laravel does, and updated every row with `a = 1`.
