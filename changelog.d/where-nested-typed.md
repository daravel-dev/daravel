### Added

- `whereNested(callback, [boolean])` on `QueryBuilder` and `ModelQuery`, Laravel's `Query\Builder::whereNested(Closure $callback, $boolean = 'and')`: the group `where(closure)` builds, with a typed `QueryBuilder` parameter, so `whereNested((q) => ...)` passes `strict-inference` where `where((q) => ...)` is reported as `inference_failure_on_untyped_parameter`. The database guide shows both forms, and the two strict-inference-clean forms of `value<T>`: a declared type (`final String? title = await query.value('title')`) or a type argument (`value<String>('title')`) (#672).

### Upgrade notes

- New public method names: `QueryBuilder.whereNested` and `ModelQuery.whereNested`. An application extension on either type that declares a `whereNested` member is now shadowed by the class's own method, which takes a `void Function(QueryBuilder)` and an optional `'and'` or `'or'` (#672).
- A query whose nested group is empty used to fail with an SQL syntax error and now runs without that condition. A `daravel_scout` database search for text on a model whose `toSearchableArray()` names no column and that searches no full-text column, and a `daravel_teorion` `Filter.multiLike([])`, now return every row the rest of the query allows, as Laravel Scout's database engine and laravel-teorion's `MultiLikeFilter` do (#672).

### Fixed

- A nested group whose closure adds no condition no longer puts an empty `()` in the SQL (`WHERE () AND ...` or `WHERE NOT ()`, a syntax error): `where(closure)`, `orWhere(closure)`, `whereNot(closure)`, `whereAny([], ...)`, `whereAll([], ...)` and `whereNone([], ...)` now add nothing for it, as in Laravel, where all of them go through `whereNested` and `addNestedWhereQuery` skips a group without a condition (#672).
