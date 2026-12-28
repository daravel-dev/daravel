### Added

- Queries: a model's query is taken as a subquery, as Laravel takes an Eloquent builder: `Post.query().whereIn('user_id', User.query().where('active', true).select(['id']))` was a `TypeError`. `whereIn`, `whereNotIn`, `whereExists`, `whereNotExists` and their `or` forms, `selectSub`, `fromSub`, `joinSub`, `union` and `unionAll` take a `QueryBuilder` or a `ModelQuery`. The inner model's global scopes hold in the subquery, and its soft deleted rows are not in it unless the query asks for them (`withTrashed()`).
- Queries: the value of a `where` can be a subquery (`where('user_id', '=', User.query().selectRaw('MAX(id)'))`), a `QueryBuilder` or a model's query. The driver refused it as a value it does not know.

### Upgrade notes

- `Subquery` is a new public name of `package:daravel/daravel.dart` and `package:daravel/database.dart`: what `QueryBuilder` and `ModelQuery` have in common as a subquery, and the type of the parameters that took a `QueryBuilder` before.
