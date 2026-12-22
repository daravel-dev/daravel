<!--
The `conventions` tool of `dartisan mcp:serve` and of mcp.daravel.dev, and
the Daravel section of AGENTS.md. `dart run tool/docs/generate.dart` fills
the include blocks and writes packages/dartisan_cli/lib/src/conventions.g.dart
(comments such as this one are left out). An agent reads all of it each
time: keep it short. The code is tested by conventions_examples_test.dart,
the commands and rule names by packages/dartisan_cli/test/conventions_test.dart.
-->

# Daravel conventions

Daravel is a Laravel-style backend framework for Dart, compiled ahead of
time. Laravel and Daravel can share a database, so wire and storage formats
(422 and error JSON, paginator and resource JSON, `personal_access_tokens`,
bcrypt, Crypt payloads, migrations, cache and jobs tables) are Laravel's on
purpose: do not change them.

## Registries, not discovery

No reflection, no build_runner. What Laravel discovers is an explicit list
in `bootstrap/`: migrations, models, seeders, jobs, policies, listeners,
commands. Create these files with the generators (`dartisan make:model`,
`dartisan make:migration`, `dartisan make:job`, ...), which add the entry
too, but for a policy only with its model, and for a listener only with its
event: `dartisan make:policy Post --model=Post`,
`dartisan make:listener NotifyAuthor --event=PostStored`. `dartisan lint`
reports a migration, model, seeder, job or command that is in no registry
(`registry_entry_missing`), but not a policy or listener: add a missing entry
of those by hand. Other code between `// <dartisan:...>` markers is
generated: do not edit it.

## Models

Keep the explicit type and the relation thunks (inference cycles):

<!-- include: packages/daravel/test/docs/conventions_examples_test.dart#model -->
```dart
static final ModelDefinition<Post> definition = ModelDefinition<Post>(
  table: 'posts',
  factory: Post.new,
  fillable: ['user_id', 'title', 'published'],
  casts: {'published': Cast.boolean},
  relations: {'user': () => BelongsTo<User>(() => User.definition)},
);
```
<!-- /include -->

After `dartisan migrate`, run `dartisan model:sync`: it writes the typed
members from the database schema (`Post.cols`, `Post.rels`,
`Post.createWith`, `post.updateWith`, accessors).

## Queries

Everything that reaches the database, cache or queue returns a Future:
`await` it, writes too. `where`, `orderByDesc` and `with_` only build the
query; its last call (`get`, `first`, `paginate`, `create`, `update`, ...)
runs it. Name columns and relations by token, not by string. Reading a
relation that is not loaded throws: use `with_`, or `await post.loadUser()`.

<!-- include: packages/daravel/test/docs/conventions_examples_test.dart#queries -->
```dart
final posts = await Post.query()
    .with_([Post.rels.user])
    .where(Post.cols.published.eq(true))
    .orderByDesc(Post.cols.id)
    .paginate(perPage: 15);
final post = await Post.findOrFail(id);
await post.updateWith(title: 'New title');
```
<!-- /include -->

## Routes and validation

`dartisan make:request` writes a form request. After changing its fields,
`dartisan request:sync` writes the typed input class (`StorePostRequestInput`):

<!-- include: packages/daravel/test/docs/conventions_examples_test.dart#request -->
```dart
final class StorePostRequest extends FormRequest<StorePostRequestInput> {
  const StorePostRequest();

  static const title = Field<String>('title');

  @override
  Map<String, Object> rules(Request request) => {
    title: Rules.required().string().max(120),
  };
}
```
<!-- /include -->

`postValidated` in `routes/api.dart` validates before the controller runs
(422 in Laravel's format) and hands it that input. Answer with a
`JsonResource` (`dartisan make:resource`), 201 for a model just created:

<!-- include: packages/daravel/test/docs/conventions_examples_test.dart#route -->
```dart
router
    .postValidated('/posts', const StorePostRequest(), posts.store)
    .name('posts.store')
    .middleware([Mw.auth()]);
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/conventions_examples_test.dart#controller -->
```dart
Future<Object?> store(Request request, StorePostRequestInput data) async {
  final user = await request.user<User>() ?? abort(401);
  return PostResource(
    await Post.createWith(userId: user.id, title: data.title),
  );
}
```
<!-- /include -->

## Time and transactions

Domain time (timestamps, expiry, schedules) is `Clock.now()`, not Dart's
DateTime.now(), so tests can `freezeTime()` and `travel(1.hours)`. A
`DB.transaction` inside another is a savepoint; queued jobs and
`Event.dispatchAfterCommit` wait for the outer commit.

## Tests and checks

Give `createApp` the test environment, `testEnv()`: without it a test runs
on the database of `.env`.

<!-- include: packages/daravel/test/docs/conventions_examples_test.dart#test -->
```dart
final db = refreshDatabase(() => createApp(env: testEnv()));

db.test('a user stores a post', () async {
  final user = await User.createWith(
    name: 'Ana',
    email: 'ana@example.com',
    password: await Hash.make('secret-123'),
  );
  final client = db.client.actingAs(user);

  (await client.post('/api/posts', json: {'title': 'Hi'})).assertCreated();
  await assertDatabaseHas('posts', {'title': 'Hi', 'user_id': user.id});

  (await client.post('/api/posts', json: {})).assertInvalid(['title']);
});
```
<!-- /include -->

`dart test test/feature/post_test.dart` runs one file. Before you finish, run
`dartisan migrate`, then `dartisan check`, which must exit 0: it compares the
models with their tables and the other generated code, runs `dartisan lint`,
`dart format`, `dart analyze` and all tests, and names the command that fixes
a finding (`--json` for one document). `--fix` runs those commands, except
`dart fix`, but changes no file with uncommitted changes: commit first, or add
`--force` when every change in the files it names is yours. A lint finding
that is wrong is silenced with `// daravel-lint-ignore: <rule>`.
