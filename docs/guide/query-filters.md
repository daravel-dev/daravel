# Query filters

`daravel_teorion` turns a listing's query string into filters, eager loads,
counts, sorts and pagination, within whitelists you declare once per model.
It is a port of [laravel-teorion](https://packagist.org/packages/teoprayoga/laravel-teorion)
with its request format, so one client works against a Laravel and a
Daravel API alike.

```bash
dart pub add daravel_teorion
dartisan make:query-filter Post
```

```dart
// lib/app/query_filters/post_query_filter.dart
final class PostQueryFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'search': Filter.multiLike(['title', 'body']).alias('q'),
    'status': Filter.enum_('status', PostStatus.values),
    'is_active': Filter.boolean().withDefault(true),
    'author_id': Filter.exact(),
    'has_comments': Filter.has('comments'),
  };

  @override
  List<String> get allowedScopes => ['published', 'popular'];

  @override
  List<String> get allowedWiths => ['author', 'tags'];

  @override
  List<String> get allowedWithCounts => ['comments'];

  @override
  List<String> get allowedSorts => ['created_at', 'title', 'views'];

  @override
  List<String> get defaultSort => ['-created_at'];
}
```

`make:query-filter` registers it in `bootstrap/query_filters.dart`; give
that map to the application, and a controller is one line:

```dart
Application.configure(basePath: basePath).withQueryFilters(queryFilters)

router.get('/posts', (request) => Post.query().filterAndPaginate(request));
router.get(
  '/posts/{id}',
  (request) => Post.query().findFiltered(request, request.param<String>('id')),
);
```

A model can name its filter instead (`with Filterable<Post>` and
`newQueryFilter()`), and any call can pass one:
`filterAndPaginate(request, AdminPostQueryFilter())`. Call
`withQueryFilters({})` then too: it is what reads the `TEORION_*` settings.
`filter(request)` returns the query, to go on with `.where(...)`, `.get()` or
`.first()`. `findFiltered` looks an id that is not a number up in the column
`uuid`; with another text key, use `filter(request)` and `where`.

## The request

| Parameter | Example | Effect |
| :-- | :-- | :-- |
| A declared filter | `?q=dart&status=published` | Applied when present (or with its default) |
| `scopes[]` | `?scopes[]=published` | The model's scope, given the whole request |
| `scopes[N]` | `?scopes[0][name]=byAuthor&scopes[0][params][author_id]=3` | The scope, given only its own parameters |
| `withs[]` | `?withs[]=author&withs[]=tags` | Eager loads (each path must be listed in `allowedWiths`) |
| `withs[]` with columns | `?withs[]=author:id,name` | Only those columns, when `allowedWithColumns` lists them |
| `withCounts[]` | `?withCounts[]=comments` | `comments_count`, when `allowedWithCounts` lists the relation |
| `withAggregates` | `?withAggregates[comments][sum][]=score` | `comments_sum_score` (also `avg`, `min`, `max`, `count`), when `allowedAggregates` lists it: `{'comments': {'sum': ['score'], 'count': []}}` |
| `sort` | `?sort=-created_at,title` | `-` for descending |
| `order[N]`, `order_by` | `?order[0][by]=title&order[0][direction]=desc`, `?order_by=title&order_direction=desc` | The legacy formats |
| `order_null_bottoms[]` | `?order_null_bottoms[]=published_at` | Rows with a NULL there come last, whatever the other sorts; not with `pagination=cursor` |
| `is_paginate`, `per_page` | `?is_paginate=1&per_page=20` | A page (`LengthAwarePaginator`) instead of every row |
| `pagination=cursor`, `cursor` | `?pagination=cursor&per_page=20` | A `CursorPaginator` |
| `max_results` | `?max_results=5` | At most that many rows, without paging |
| `with_trashed`, `only_trashed` | `?with_trashed=1` | On soft-deleting models |
| `visibles[]`, `hiddens[]` | `?hiddens[]=email` | Hides attributes, or shows hidden ones you list in `allowedVisibles` |

Without `is_paginate` or `pagination`, every matching row comes back, as in
laravel-teorion, unless the request has `per_page` or `max_results`: then at most
that many do. With both, `max_results` counts. They are capped at
`TEORION_MAX_PER_PAGE` (100, the `max:100` of the validation rules). A value below
1 or one that is no number, and a page without either, means the default
(`TEORION_DEFAULT_PER_PAGE`, 10).

`pagination=cursor` needs a sort by columns that the rows hold; without any sort,
the list goes by the model's key. What a cursor cannot follow answers 400 and names
the parameter (`Sort column [comments_count] cannot be used with cursor
pagination.`):

- `order_null_bottoms[]`;
- a sort of `customSorts` or `sortScope` by an expression (`orderByRaw`), or by a
  column of a joined table that is not selected;
- a sort by a value the query computes, such as `comments_count`, except on SQLite;
- a sort by a column of bytes or lists.

An order of your own that is one of these (`defaultSort`, a scope) refuses
`pagination` itself. A `cursor` that is not one of the list gives the first page. A
walk visits every row only when the sort is unique, so end it with the key
(`?sort=title,id`), and it can leave out rows that hold `NULL` in a sorted column
([Database](database.md#pagination)).

A sort column or scope outside its whitelist answers 400 with
laravel-teorion's message (`Sort column [password] is not in the allowed
sorts list.`), as does a required filter that is missing. Relations outside
`allowedWiths`, which lists full paths (`author` does not open
`author.posts`), hidden attributes outside `allowedVisibles` (none by
default: laravel-teorion lets a client un-hide anything, Daravel does not),
and allowed scopes the model does not define, are skipped, unless
`TEORION_STRICT` (`APP_DEBUG` by default) refuses them too.

A client reaches only the columns you list for a relation, by relation
path: `withs[]=author:name` loads that one, `withs[]=author` all of the
list, and so does `withs[]=author.country` for the `author` on its way. A
relation without a list, or with an empty one, is loaded whole, and asking it for columns is
refused, as is any other column (skipped, or in strict mode `Column
[password] of relation [author] is not in the allowed with columns list.`).
The keys the relation matches on are added, so `author:name` still finds its
author. List plain column names: `users.name` opens nothing, and a relation
whose list has no other name is not loaded.

```dart
@override
Map<String, List<String>> get allowedWithColumns => {
  'author': ['id', 'name', 'avatar'],
  'author.country': ['name'],
};
```

## Filters

| Filter | SQL |
| :-- | :-- |
| `Filter.exact()` | `col = ?` |
| `Filter.like()`, `Filter.multiLike([...])` | `col LIKE %?%`, `(a LIKE %?% OR b LIKE %?%)` |
| `Filter.boolean()` | `col = 1` or `0` |
| `Filter.null_()` | `col IS NOT NULL` for a true value, `IS NULL` otherwise |
| `Filter.enum_(col, values)` | `col = ?` for one of `values`; another value matches nothing |
| `Filter.in_()` | `col IN (...)` from `a,b` or `col[]=a&col[]=b` |
| `Filter.date()`, `Filter.dateRange(col, 'start_date', 'end_date')` | `DATE(col) = ?`, `col BETWEEN ? AND ?` |
| `Filter.between()`, `Filter.range()` | `BETWEEN` from `a,b`; `>=`/`<=` from `<param>_min` / `<param>_max` |
| `Filter.gt(col, orEqual)`, `Filter.lt(...)` | `col > ?`, `col < ?` |
| `Filter.has('comments')` | `EXISTS` / `NOT EXISTS` |
| `Filter.jsonContains()` | `whereJsonContains(col, value)` |
| `Filter.callback((query, value, param, request) {...})` | Yours |
| `Filter.scope('name')` | A model scope, given the request (laravel-teorion's `ScopeFilter`) |
| `Filter.scopeValue('name')` | A model scope, given the filter's value after `alias` and `withDefault` (Daravel-only) |
| `Filter.macro('name')` | A type registered with `FilterMacroRegistry.register` |

Each takes `.alias('q')`, `.withDefault(value)` and `.required()`. A `range`
with the alias `v` reads `v_min` and `v_max`, and `views_min` or `views_max`,
those of its declared name, only for an end whose alias is not sent: where both
are, the alias counts, as with every filter. `dateRange` names its parameters
itself, so an alias does nothing there. The default of both is a list of the
two ends, for a request without either, and `null` leaves an end open:
`Filter.range().withDefault([100, null])`. Required, they need one of the two
ends; the declared name alone (`?views=1`) is none. The names with an underscore
(`enum_`, `in_`, `null_`) avoid Dart keywords.

With both ends, `Filter.dateRange()` compares with the start of the last day,
as `BETWEEN` does: send the end with its time to take in the day up to its
last second (`end_date=2026-12-31 23:59:59`). A column with fractions of a
second still has rows after that; there, declare the range half open, with
`'from': Filter.gt('created_at', true)` and `'before': Filter.lt('created_at')`,
and send the day after the last one (`from=2026-12-01&before=2027-01-01`).

### Scopes and sorts in the model

To keep the listing queries in the model, as Laravel scopes that take their
argument, map the URL parameters onto them: `Filter.scopeValue` calls the
scope with the value, and `sortScope` sends every allowed sort to one scope
with `[column, direction]`. The model then knows nothing of the request or
the parameters' names.

```dart
// In the model's definition:
scopes: {
  'search': (q, args) => q.where('title', 'like', '%${args.first}%'),
  'sortBy': (q, args) => switch (args[0]) {
    'popularity' => q.orderBy('views', args[1]! as String),
    final column => q.orderBy(column! as String, args[1]! as String),
  },
},

final class PostQueryFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'search': Filter.scopeValue('search').alias('q'),
  };

  @override
  List<String> get allowedSorts => ['title', 'popularity'];

  @override
  String? get sortScope => 'sortBy';
}
```

A sort goes to its `customSorts` entry first, then to `sortScope`, then to
`ORDER BY column`; the default sort takes the same way, and only
`allowedSorts` reach any of them. `Filter.scope` keeps laravel-teorion's
behaviour and passes the request. A scope the model does not define is
skipped. With `TEORION_STRICT`, `Filter.scopeValue` throws then, while
`Filter.scope` still skips it. A `sortScope` the model does not define always
throws, at the first sort.

## Validation, docs and audit

`PostQueryFilter().validationRules` gives a form request the rules of the
listing parameters and each filter (laravel-teorion's
`HasQueryFilterRules`); `openApiParameters` describes them for an API
reference. A range has its two ends there (`views_min`, `views_max`).

With `TEORION_AUDIT_ENABLED=true`, each listing dispatches `QueryAudited`
with a fingerprint (SHA-256 of the filter, the model and the request's
parameters, their order and the page aside), the terminal mode, the result
count, the duration and the user; `TEORION_AUDIT_LOG` logs it too and
`TEORION_AUDIT_SAMPLE_RATE` audits a share of fingerprints, always the same
ones.

## Differences from laravel-teorion

- `order_null_bottoms[]` takes allowed sort columns only, quoted;
  laravel-teorion writes the value into SQL as it comes.
- `withs[]=relation:columns` takes only the columns `allowedWithColumns`
  lists; laravel-teorion passes any column, hidden ones included.
- `Filter.range()` and `Filter.dateRange()` apply when their own
  parameters are there (`views_min`, `start_date`); laravel-teorion also
  needs the declared parameter itself.
- Refusals are 400 instead of 500.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `php artisan make:query-filter PostQueryFilter` | `dartisan make:query-filter Post` | `QueryFilterRegistry` | Registered in bootstrap/query_filters.dart (no reflection). |
