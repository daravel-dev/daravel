# Getting started

> [!TIP]
> **Give your coding agent the Daravel guide.** It is an MCP server at
> `https://mcp.daravel.dev/mcp`: free, no account, read-only, in English and
> Indonesian, the latest guide, from the main branch. To add it to Claude Code:
>
> ```bash
> claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp
> ```
>
> Other clients take the URL as a remote (Streamable HTTP) server;
> [mcp.daravel.dev](https://mcp.daravel.dev) shows the rest. Inside a
> project, [`dartisan mcp:serve`](dartisan.md#ai-coding-agents-mcp) is the
> local counterpart that also knows the project itself.

## Requirements

- Dart SDK `^3.14` (Flutter 3.50 or later ships it).
- Nothing else for SQLite: `package:sqlite3` downloads a hash-verified
  SQLite build at build time and ships it with your app. To use the
  operating system's library instead, add to `pubspec.yaml`:

  ```yaml
  hooks:
    user_defines:
      sqlite3:
        source: system
  ```

## Create a project

```bash
dart pub global activate dartisan_cli     # from pub.dev
dartisan new blog                  # api template: auth, users, tokens, tests
dartisan new tiny --template=minimal
cd blog
dartisan migrate --seed
dartisan serve --watch   # hot reload
```

Every project has a project-bound CLI, `bin/dartisan.dart`, that knows your
application (`createApp()` in `bootstrap/app.dart`). Inside a project the
global `dartisan` runs it, so `dartisan` alone lists every command, including
your own, and `dartisan migrate --help` shows a command's options.
`dart run bin/dartisan.dart <command>` is the same without the global tool.

The `dartisan` from pub.dev writes `^<version>` constraints on the packages
on pub.dev. Run from a clone of the Daravel repository instead (`dart run
packages/dartisan_cli/bin/dartisan.dart new`, `dart pub global activate
--source path`, or an executable compiled inside the clone), `dartisan new`
stops and names the options, because the templates of a clone can use APIs
that pub.dev does not have yet:

```bash
dart run packages/dartisan_cli/bin/dartisan.dart new ../blog --path-deps
```

`--path-deps` writes `path:` dependencies on that clone's packages
(`daravel`, `daravel_mysql`, `dartisan_cli`, `daravel_test` and
`daravel_lints`), `--path=<checkout>` on another clone, `--source=git` on
the git repository, and `--source=pub` takes the packages on pub.dev
anyway. A `dartisan` that a git dependency put in the pub cache is not a
clone, but it stops the same way and names `--source=git --ref=<commit>`
with its own commit; `--path-deps` refuses there, since `dart pub cache
clean` deletes the pub cache.

## Project structure

The layout mirrors Laravel 12:

| Path | Purpose |
| :-- | :-- |
| `bootstrap/app.dart` | `createApp()`: routing, middleware, auth, rate limits, exceptions |
| `bootstrap/*.dart` | explicit registries: migrations, seeders, jobs, policies, listeners, commands |
| `routes/api.dart`, `routes/web.dart`, `routes/console.dart` | routes and the schedule |
| `lib/app/http/controllers`, `requests`, `resources` | HTTP layer |
| `lib/app/models`, `jobs`, `events`, `listeners`, `policies` | domain |
| `database/migrations`, `seeders`, `factories` | schema and data |
| `test/feature`, `test/unit`, `test/conformance` | tests |
| `AGENTS.md` | Daravel's conventions for AI coding agents ([dartisan](dartisan.md#ai-coding-agents-mcp)) |

Daravel uses no reflection and no code generation at build time. What
Laravel discovers automatically is listed explicitly in `bootstrap/`;
`dartisan make:*` generators add the entries for you, and
`dartisan lint` reports migrations, seeders, jobs, commands and models missing
from their registry. It does not check policies and listeners.

## Generators

```bash
dartisan make:model Post --migration --factory
dartisan make:controller PostController --api --model=Post
dartisan make:request StorePostRequest
dartisan make:job PublishPost
```

Templates live in `dartisan_cli`; `stub:publish` copies them into `stubs/`
so you can change them.

### A new table, in order

Migrate before you write code that reads the new columns:

```bash
dartisan make:model Order --migration
# write the columns into the new file in database/migrations/
dartisan migrate
dartisan model:sync      # writes order.total, Order.cols.total, ... into the model
# then the controller, requests, resources and policy that use them
```

`dartisan migrate` compiles the whole application, `model:sync` does not but
needs the table. Code that already says `order.total` therefore stops the
migration that `total` comes from. When that happened, comment out the
routes and the entries in `bootstrap/` that lead to the code, with their
imports, run the two commands and put the lines back.

## Strings or typed

Daravel takes the strings Laravel taught you: middleware aliases, column and
relation names, rule strings. Most of them also have a typed form, which
Daravel provides (`Mw`, the `Rules` chain, the duration shorthand) or which
`dartisan model:sync` writes into each model (`cols` and `rels`). Both forms
are Daravel, and neither is deprecated. At run time a typed form is the string
it stands for, so the SQL, the middleware and the validation errors are the
same, and the two mix in one list or one query. What the typed form adds: the
compiler checks it, the editor lists what fits after `Mw.`, `Post.cols.` or
`Rules.required().`, and when a column or relation is renamed, `model:sync`
writes the new token, so every place still using the old one stops compiling
instead of failing when it runs.

For that reason we recommend the typed form for rules and columns, and a new
project asks for it: its `analysis_options.yaml` turns on
`string_validation_rule` and `string_column_name`, so `dartisan lint` and
`test/architecture_test.dart` report a string such as
`Post.where('views', '>=', 10)` or `Post.query().orderByDesc('id')`, though
it works. `dartisan lint --fix` rewrites such strings. To write Laravel's
strings instead, set the two rules to `false`; leave `prefer_sql_identifier`
on, which is about safety, not style.

<!-- strings-and-typed-table -->

| Task | Strings | Typed |
| :-- | :-- | :-- |
| Middleware | `['auth', 'throttle:60,1']` | `[Mw.auth(), Mw.throttleLimit(maxAttempts: 60)]` |
| Conditions | `.where('published', true)` | `.where(Post.cols.published.eq(true))` |
| Ordering | `.orderByDesc('id')` | `.orderByDesc(Post.cols.id)` |
| Eager loading | `.with_(['posts.comments'])`, `.withCount('posts')` | `.with_([User.rels.posts.comments])`, `.withCount(User.rels.posts)` |
| Validation | `'required\|email\|max:255'` | `Rules.required().email().max(255)` |
| Durations | `const Duration(minutes: 10)` | `10.minutes` |

More on each: [middleware](routing.md#middleware),
[querying](database.md#querying), [typed relation
paths](orm.md#typed-relation-paths), [validation](validation.md) and
[time](helpers.md#time).

Each pair below runs in `packages/daravel/test/docs/strings_and_typed_test.dart`,
which checks that both forms send the same SQL with the same bindings, answer
with the same statuses and validation errors, and keep a value for the same
time. Middleware, as aliases and as `Mw` tokens:

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-middleware -->
```dart
router.get('/feed', feed).middleware(['auth', 'throttle:60,1']);
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-middleware -->
```dart
router.get('/feed', feed).middleware([
  Mw.auth(),
  Mw.throttleLimit(maxAttempts: 60),
]);
```
<!-- /include -->

A query, with column names and with `Post.cols`:

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-query -->
```dart
final posts = await Post.query()
    .where('published', true)
    .orderByDesc('id')
    .get();
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-query -->
```dart
final posts = await Post.query()
    .where(Post.cols.published.eq(true))
    .orderByDesc(Post.cols.id)
    .get();
```
<!-- /include -->

Eager loading, with relation names and with `User.rels`:

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-eager -->
```dart
final users = await User.query()
    .with_(['posts.comments'])
    .withCount('posts')
    .get();
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-eager -->
```dart
final users = await User.query()
    .with_([User.rels.posts.comments])
    .withCount(User.rels.posts)
    .get();
```
<!-- /include -->

Validation, with rule strings and with the `Rules` chain:

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-validation -->
```dart
final data = await request.validate({
  'name': 'required|string|max:255',
  'email': 'required|email|max:255',
});
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-validation -->
```dart
final data = await request.validate({
  'name': Rules.required().string().max(255),
  'email': Rules.required().email().max(255),
});
```
<!-- /include -->

A duration, as a `Duration` and with the shorthand, which is not a constant
(where Dart needs one, write `const Duration(...)`):

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#strings-duration -->
```dart
final stats = await Cache.remember(
  'stats',
  const Duration(minutes: 10),
  Stats.compute,
);
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/strings_and_typed_test.dart#typed-duration -->
```dart
final stats = await Cache.remember(
  'stats',
  10.minutes,
  Stats.compute,
);
```
<!-- /include -->

Some APIs take only strings so far:

- **On a model:** the relation name of `relatedQuery`, `related`,
  `relationLoaded`, `loadMissing`, `attach`, `detach`, `sync`,
  `syncWithoutDetaching`, `toggle` and `updateExistingPivot`, and the column
  of `increment` and `decrement` (a token's `name` is its string:
  `post.increment(Post.cols.views.name)`).
- **On a model query:** the column of `whereIn`, `whereNotIn`, `whereNull`,
  `whereNotNull`, `whereBetween`, `whereNotBetween`, `whereColumn`,
  `whereLike`, `whereNotLike`, `whereDate`/`whereYear`/`whereMonth`/`whereDay`,
  `whereJsonContains` and `whereJsonLength`, the columns of `whereAny`,
  `whereAll` and `whereNone`, and those of their `or…` forms. For the first
  six, pass a typed condition to `where` (or `orWhere`) instead:
  `inValues`, `notInValues`, `isNull()`, `isNotNull()`, `between` and
  `notBetween`. The column of `selectVector`, `orderByVectorDistance` and
  `whereVectorSimilarTo` is a string too.
- **`DB.table(...)` queries** have no model, so no `cols`: their columns are
  strings, as in Laravel.
- **Middleware that packages register** (`role`, `permission`, `session`,
  `csrf`, `teobiefy`, ...) has no `Mw` token yet.
- **`request.validate`** takes field names as strings; a form request names
  its fields with `Field<T>` constants ([Typed input](validation.md#typed-input)).

## Inspecting the application

```bash
dartisan db:show                      # tables with column and row counts
dartisan db:table users --limit=5     # columns, then the first rows
dartisan tinker "await User.query().where('email', 'test@example.com').count()"
```

`tinker` evaluates one Dart expression inside the booted application (models
are imported for you) and prints the result, models and collections as JSON.
Dart has no `eval`, so each call compiles a small program and boots the
application again; it is one-shot, not a REPL.

## Build and run

```bash
dartisan build           # dart build cli → build/server/bundle
APP_ISOLATES=4 ./build/server/bundle/bin/server
dartisan build --docker  # multi-stage Dockerfile
```

The bundle is a directory: `bin/server` plus `lib/` with the bundled SQLite
and, when built on Linux, the compiled application (`libdartaotserver.so`,
which `bin/server` starts). Deploy the whole directory. See [Deployment](deployment.md).
