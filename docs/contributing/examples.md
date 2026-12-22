# How Daravel examples are written

This page is for contributors. It is not part of the user guide.

An example shows a Laravel developer what their code looks like in Daravel.
It should read the way their own code will read: Laravel's names, Daravel's
fluent and typed APIs, and current Dart. Every example compiles. If a rule
here does not fit an example, reconsider the example first.

## Where examples live, and what checks them

| Where | Its code comes from | What fails when it drifts |
| :-- | :-- | :-- |
| `docs/guide/*.md` | `<!-- include: path#region -->` blocks: regions of `packages/daravel/test/docs/guide_examples_test.dart`, `database_examples_test.dart` next to it (the models with relations of the database and ORM pages), `security_examples_test.dart` next to it (auth, feature flags, HTTP client, broadcasting), and the `test/guide_examples_test.dart` of `packages/daravel_mcp`, `packages/daravel_session` and `packages/daravel_permission` | `dart run tool/docs/generate.dart --check` |
| The table of `README.md` / `README.id.md` | regions `showcase-*` of `packages/daravel/test/docs/showcase_examples_test.dart` | the last test of that file compares every Dart cell |
| The code tabs of daravel.dev | `tool/docs/landing.dart` reads the same `showcase-*` regions, and the PHP of the README table's rows | `generate.dart --check`, when a region or a row is gone, or a tab's row shows other Dart |
| The section "Strings or typed" of `docs/guide/getting-started.md` (and `id/`), and the panel of the same name on daravel.dev | regions `strings-*` and `typed-*` of `packages/daravel/test/docs/strings_and_typed_test.dart`: include blocks in the guide, read by `tool/docs/landing.dart` for the panel; the code spans of the section's table are code of those regions; the file is formatted at 66 columns (`// dart format width=66`), so two panes fit side by side | `generate.dart --check` for the blocks and the panel's regions; the last test of that file for the table |
| `packages/daravel/README.md` / `README.id.md` (pub.dev) | include blocks: regions `readme-*` of `packages/daravel/test/docs/package_readme_examples_test.dart` and `package_readme_server.dart`; the code spans of its inline table and of its point 6 are code of the `readme-table-*` regions of that test | `generate.dart --check` for the blocks; the last test of that file for the code spans |
| The guide pages of `daravel_excel`, `daravel_medialibrary`, `daravel_activitylog`, `daravel_livekit`, `daravel_google`, `daravel_payments` and `daravel_teobiefy`, and the READMEs of `daravel_excel`, `daravel_medialibrary`, `daravel_google` and `daravel_teobiefy` | include blocks: regions of that package's `test/guide_examples_test.dart` | `generate.dart --check` |
| `docs/guide/architecture.md`, `configuration.md`, `localization.md`, `security.md` and `s3.md`, and the README of `daravel_s3` | include blocks: regions of `packages/daravel/test/docs/foundation_examples_test.dart` (the first four) and `packages/daravel_s3/test/guide_examples_test.dart` (S3, on the in-memory S3 server of its `test/support`) | `generate.dart --check` |
| The section "When something fails" of `docs/guide/testing.md` | include blocks: regions `storm-*` of `packages/daravel_redis/test/storm/guide_examples_test.dart` | `generate.dart --check` |
| `docs/conventions.md`: the `conventions` tool of `mcp:serve` and mcp.daravel.dev, and `AGENTS.md` | include blocks: regions of `packages/daravel/test/docs/conventions_examples_test.dart`; `generate.dart` writes the text into `dartisan_cli` | `generate.dart --check` for the blocks; the last test of that file for the code spans; `packages/dartisan_cli/test/conventions_test.dart` for the commands and registries it names |
| Other inline blocks (most guide pages, other package READMEs) | nothing | nothing: keep them short, or move them into a region |

To change an included example, edit the test, run it, then run
`dart run tool/docs/generate.dart`. An included block is the same in a
translation (`README.id.md`, `docs/guide/id/`), so its comments stay in
English there, and changing it does not make the translation stale.

## The rules

**1. Daravel's API where Laravel has one.** Reach for the helper before plain
Dart: the generated model statics, `abort*`, `Response.*`, `dataGet`, `now()`.

```dart
final post = (await Post.query().find(request.param<int>('post')))!; // before
final post = await Post.findOrFail(request.param<int>('post')); // after
```

**2. Typed and fluent forms over strings, when both exist.** Middleware
through `Mw.*`, rules through `Rules` chains, columns through `Model.cols`,
relations through `Model.rels`. Keep the string form on the pages that teach
it (the validation DSL, `DB.table()` queries, aliases that have no token
yet). The opt-in lints `string_validation_rule` and `string_column_name` of
`daravel_lints` say the same.

```dart
}, middleware: const ['auth', 'throttle:writes']); // before
}, middleware: [Mw.auth(), Mw.throttle('writes')]); // after

'title': 'required|string|max:120', // before
'title': Rules.required().string().max(120), // after

.with_(['posts']).withCount('posts').where('active', true) // before
.with_([User.rels.posts])
.withCount(User.rels.posts)
.where(User.cols.active.eq(true)) // after
```

**3. Durations with the shorthand.** `5.seconds`, `60.minutes`; a
`const Duration` only where Dart needs a constant (a `const` list, a default
value, a `static const`). Use `fromNow` and `ago`, never `DateTime.now()`,
which ignores `freezeTime()`.

```dart
expiration: DateTime.now().add(const Duration(minutes: 15)), // before
expiration: 15.minutes.fromNow, // after
```

**4. `const` where it is needed or free, never as decoration.** The
repository does not enable `prefer_const_constructors`; `unnecessary_const`
(from `package:lints`) is on, so there is no `const` inside a `const`
literal. Keep `const` on the value objects the framework stores
(`const StorePostRequest()`, `const PublishPost(1)`, `static const cols`,
`Field`). Drop it where it forces a string form.

```dart
await request.validate(const {'avatar': 'required|image|max:2048'}); // before
await request.validate({'avatar': Rules.required().image().max(2048)}); // after
```

**5. `final`, inferred local types, each type written once.** `var` is
flagged (`prefer_final_locals`). Write a local's type only where inference
needs it; a top-level registry keeps its declared type. Let the parameter
give a map its type: `json: {'title': 'x'}`, not
`json: <String, Object?>{...}`.

```dart
final List<CommandFactory> commands = <CommandFactory>[...horizonCommands]; // before
final List<CommandFactory> commands = [...horizonCommands]; // after

router.get('/posts', (Request request) async { return X; }); // before
router.get('/posts', (request) => X); // after
```

**6. Short lambdas and tear-offs.** `=>` for one expression; no `async` on an
arrow that only returns a future; a tear-off when the lambda only forwards.
The exception is a `late` field set in `setUp`:
`tearDown(() => app.shutdown())` stays a lambda, since a tear-off would read
the field before `setUp` ran.

```dart
retry(3, (attempt) async => fetchRate(attempt)); // before
retry(3, fetchRate); // after

Cache.remember('stats', 60.seconds, () => Stats.compute()); // before
Cache.remember('stats', 60.seconds, Stats.compute); // after
```

**7. No `!`, no `as` on input, no `print`.** In Laravel a missing record or
file is a 404 or a 422, so the example does the same: `findOrFail`,
validated `data.file('cover')`, `abortIf`, typed accessors. Log with
`Log.*`.

```dart
final cover = (await request.file('cover'))!; // before

final data = await request.validate({'cover': Rules.required().image()});
final cover = data.file('cover'); // after
```

**8. Modern Dart that reads like PHP.** Use collection `if` and `for`,
null-aware elements (`{'note': ?note}`; the `use_null_aware_elements` lint
asks for them), records and destructuring (`final (paid, unpaid) = ...`),
`switch` expressions for an allow-list (Laravel's `match`), `_` for an
unused parameter, and dot shorthands for enum-like named arguments
(`shape: .paginated`). Avoid in examples: primary constructors (the
generators do not write them yet), declaring extension types or extensions,
sealed hierarchies, `.then()` chains, `forEach` with a function literal.

**9. Controllers in routes, closures for one-liners.** Laravel's route files
name controller actions. A block closure makes the formatter split the
chain.

```dart
router // before
    .post('/posts', (request) async {
      // ...
    })
    .name('posts.store');

router // after
    .postValidated('/posts', const StorePostRequest(), posts.store)
    .name('posts.store');
```

**10. Laravel's names and shapes.** `posts.store`, `StorePostRequest`,
`PostResource`, `SendWelcomeEmail` (a job is named for what it does, without
a `Job` suffix), and `bootstrap/app.dart` as one
`Application.configure()...create()` chain. Name variables as Laravel's docs
do (`$user` is `user`, `$request` is `request`). A file path comment
(`// routes/api.dart`) goes on the first line when the place of the code
matters.

**11. Imports once, few comments.** `import 'package:daravel/daravel.dart';`
once per page, not in every block. A comment says what Laravel does
differently or what a value means (`// 201 Created`); it never narrates the
code.

**12. Every block compiles and is formatter output at 80 columns.** Prefer
an include of a region over an inline block. A job declares `jobName` and
`toJson` (it does not compile without them), and `@override` stands on its
own line, as the formatter writes it. An elided body is a `// ...` comment
inside a body that compiles:

```dart
@override
Future<void> handle(JobContext ctx) async {
  // ...
}
```

A region is formatted at the indentation it has in its test: the body of a
method loses the columns of the class and the method, and its lines wrap
earlier than the reader's would. When the width matters, put the region at
the top level of the test.

**13. The same code everywhere.** The landing tabs, the README table, the
guide and the generated starter show one idiom per task: change the region,
and they change together. The landing puts the Laravel and Daravel panes
side by side from 1600 pixels wide (room for 80 columns a side) and one
above the other below that, so an 80-column line fits on a desktop; on a
phone (41 columns) a longer line scrolls. Shorter `showcase-*` regions read
better there.

## Testing what an example claims

The test of an example checks what its text says. A queue fake records a
job when it is dispatched, so "pushed after the outer commit" and "dropped
on a rollback" are checked with the real `sync` queue of the test
application, and a fake only for what it receives.
