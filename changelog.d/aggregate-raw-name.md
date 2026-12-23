### Changed

- An aggregate of a bare name in raw SQL (`sum(DB.raw('weight'))`) on a query with `having` over a join, without a selection, may be a column of any of its tables, as with Laravel and as `sum('weight')` is; it failed for a column of a joined table.

### Upgrade notes

- Breaking: an aggregate of a bare name in raw SQL on a query with `having` over a join, without a selection: a name that two of the tables have (`sum(DB.raw('id'))`) was the column of the query's own table, and is now refused by the database as ambiguous: select the one that is meant, `select(['orders.id'])`. Other raw SQL (`sum(DB.raw('n * 2'))`) reads the query's own table, as before.
- Breaking: on a query with `having` and `distinct()`, with or without a join, an aggregate of a bare name in raw SQL (`sum(DB.raw('weight'))`) reads the distinct values of that column, as `sum('weight')` does, instead of the distinct rows of the table. The answer differs when the query has a `limit`, which then counts values, and PostgreSQL refuses an `orderBy` of another column beside it.
