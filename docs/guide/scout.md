# Search (daravel_scout)

`daravel_scout` is Laravel Scout's `database` engine: the search runs on the
model's own table, with no index to keep in sync. On PostgreSQL with pgvector, or
on MariaDB 11.7 or newer, it also searches by meaning.

```bash
dart pub add daravel_scout
```

## Searching

Mix `Searchable` into a model and name the columns to search. A fresh model has
no attributes, so `toSearchableArray` must list them, as in Scout.

```dart
import 'package:daravel_scout/daravel_scout.dart';

final class Post extends Model with Searchable {
  // ... definition and accessors

  @override
  Map<String, Object?> toSearchableArray() => {'title': null, 'body': null};

  @override
  List<String> get searchUsingFullText => const ['body'];

  @override
  List<String> get searchUsingPrefix => const ['title'];
}

final posts = await Scout.search(
  Post.definition,
  'laravel',
).where('published', true).take(10).get();
```

Each column matches with `LIKE` (`ILIKE` on PostgreSQL), `query%` for a prefix
column. A numeric query also matches the key when `toSearchableArray` lists it
(`{'id': null, 'title': null, 'body': null}`) and it is an integer that the
database counts. Results come newest first; with full text columns on PostgreSQL,
by relevance; with full text columns on MySQL or MariaDB, in the order in which the
database finds them, so name one with `orderBy` when it matters. All this is as in
Scout, and so are `whereIn`, `whereNotIn`, `orderBy`, `first`, `keys`, `paginate`,
and `constrain` for more of the database query.

`searchUsingFullText` is Scout's `#[SearchUsingFullText]`: PostgreSQL `tsvector`
and MySQL or MariaDB `MATCH`, which needs a `FULLTEXT` index on exactly those
columns. `fullTextOptions` sets the `mode` (`phrase` or `websearch` on PostgreSQL,
`boolean` on MySQL and MariaDB) and, on PostgreSQL,
the `language` (`english`), both of the match and of the order. SQLite has no full text search, so a full text column throws there.

There is no `scout:import` and no `scout:flush`: rows are searched where they are,
so there is no index to fill or to empty, and with Scout's `database` engine
`scout:flush` does nothing either. Models that are soft deleted are left out;
`constrain((q) => q.withTrashed())` finds them too, as Scout's `withTrashed` does.

On PostgreSQL a row does not match when one of several full text columns is
`NULL`, even if another holds the word, as in Laravel: the index on the joined
columns only serves this form of the condition. Make the columns
`NOT NULL DEFAULT ''`, or search a single one.

## Search by meaning

Set the vector column and what to embed, and give Scout a function that turns
texts into vectors. Scout uses `laravel/ai` for that; here it is yours to plug in,
in `createApp()`, so that every worker isolate and command has it.

```dart
@override
String? get searchableEmbeddingColumn => 'embedding';

@override
Object? toSearchableEmbedding() => body; // or a List<num> you already have

// Future<List<List<double>>> embed(List<String> texts)
Scout.embedder = myEmbeddingService.embed;
await Scout.makeSearchable(posts); // writes the vectors

final similar = await Scout.search(
  Post.definition,
  'deploying apps',
).semantic(0.7).get();

final both = await Scout.search(
  Post.definition,
  'deploying apps',
).hybrid(textWeight: 1, semanticWeight: 2).get();
```

What `scout:import` does for this engine in Laravel is to write the vectors of the
rows that are there already; here that is one line, in a command of yours or in a
migration: `await Post.definition.query().chunkById(500, Scout.makeSearchable);`.

`semantic` keeps rows at least that alike (0.6 by default), nearest first.
`hybrid` fuses the text and the meaning ranks with reciprocal rank fusion, as Scout
does; it ranks the first 1 000 of each, and `get()` returns at most 1 000 models, with
or without a larger `take`. Neither combines with `orderBy`. The column comes from `table.vector`
([Database](database.md#vector-columns)); on SQLite and MySQL these throw.

`hybrid(rerank: true)` then orders the first 1 000 fused models by their cosine
similarity to the query's vector, computed in Dart (`Float32x4`) on the vectors the
database returned with them, so the embedding column must stay selected. The
[package README](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_scout/README.md#rerank)
has the measured cost.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `use Searchable; public function toSearchableArray()` | `with Searchable; toSearchableArray()` | `Searchable.toSearchableArray` | the database engine only |
| `#[SearchUsingFullText(['body'])]` | `List<String> get searchUsingFullText => ['body']` | `Searchable.searchUsingFullText` |  |
