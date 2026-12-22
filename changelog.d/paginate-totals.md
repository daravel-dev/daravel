### Changed

- `count()`, `sum()`, `avg()`, `min()` and `max()` of a union, or of a query with `having`, read the rows of that query as a subquery, as Laravel does: a union, where they failed or read its sides as rows of their own, and a query with `groupBy` and `having`, where they gave the value of the first group. `count()` of a `distinct()` query, which was SQL no database takes, is the number of its distinct rows.

### Upgrade notes

- Breaking: the total of `paginate()` and `paginateJson()` on a query with `groupBy` is the number of groups; it was the number of rows in the first group, so `total`, `last_page` and `links` change, and pages that were missing appear. The total of a union, and of a query with `having`, is likewise the number of rows it returns. An application that corrected the total itself drops that.
- Breaking: on a query with `having`, or a union, `count()`, `sum()`, `avg()`, `min()` and `max()` read the columns the query selects, and its `limit` and `offset`, instead of those of the table: `groupBy(['user_id']).havingRaw('COUNT(*) > 1').count()` was the size of the first group and is the number of groups, and `sum('orders.amount')` there fails: write `sum('amount')`, with `amount` in the selection if there is one. PostgreSQL, and MySQL by default, refuse `count()` on such a query without a `select()` of what it groups by. `groupBy()` without `having` keeps the value of the first group, as in Laravel.
- Breaking: MySQL and MariaDB refuse to count a grouped query, a union, or one with `having`, that selects two columns of one name (`posts.id` and `users.id`, or `*` in a union of joins; error 1060 `Duplicate column name`), as with Laravel: select the columns, with an alias for one of the two.

### Fixed

- `paginate()` tells the right total for a query with `groupBy`, `having` or `distinct` and for a union: the number of rows it returns, counted as `SELECT COUNT(*) FROM (<the query>)` as in Laravel. It told the count of the first group, failed on an alias in `having`, on `distinct` and on a union of two columns, and told the count of one side for a union of one. For `distinct()` Laravel's total counts the rows as if they were not distinct; Daravel's is the number of distinct rows.
- `lockForUpdate().paginate()` and `sharedLock().paginate()` work on PostgreSQL, which refuses a lock on a count: the page is locked, its count is not. MySQL and MariaDB lock what they count, as before and as in Laravel.
