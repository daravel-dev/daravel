### Fixed

- `latestOfMany`, `oldestOfMany` and `ofMany` hold the one picked row everywhere, as in Laravel. The relation query only ordered the rows, so `user.relatedQuery('latestOrder').delete()` deleted every order of the user, `update` changed them all, and `get`, `count` and `sum` read them all; `whereHas`, `withCount` and the other aggregates looked at every row too. A row the related model's global scopes hide is no longer picked: eager loading gave `null` for a parent whose latest row was hidden by a scope. Eager loading no longer reads every row that shares the largest value, only the picked one.

### Upgrade notes

- Breaking: a query on a `latestOfMany`, `oldestOfMany` or `ofMany` relation (`relatedQuery`, `whereHas`, `withCount`, an eager-load constraint) holds only the picked row, and a condition you add filters that row instead of taking part in the pick: `relatedQuery('latestOrder').where('status', 'paid')` is empty when the latest order is not paid. For the latest paid order, or for all the rows, use the `HasMany` relation: `relatedQuery('orders').where('status', 'paid').orderBy('id', 'desc').first()`. A row whose column is `NULL` is never picked.
