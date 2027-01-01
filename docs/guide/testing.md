# Testing

`package:daravel_test` drives your application without opening sockets:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#testing -->
```dart
(await client.get('/api/posts'))
    .assertOk()
    .assertJsonPath('data.0.title', 'Hello')
    .assertJsonPath('meta.total', 1);

(await client.post(
  '/api/posts',
  json: {'title': 'x'},
)).assertUnauthorized().assertJsonPath('message', 'Unauthenticated.');

(await client.get('/api/posts/99')).assertNotFound();
```
<!-- /include -->

- `TestClient(app)` with `actingAs(user)`, `withToken(token)`, `browser()`,
  `withSession`, `withCookie`, `followingRedirects()`,
  `withHeaders`, `withoutExceptionHandling()`.
- `TestResponse` assertions: status helpers, `assertJson`,
  `assertExactJson`, `assertJsonPath`, `assertJsonPathExists`,
  `assertJsonMissingPath`, `assertJsonStructure`,
  `assertJsonValidationErrors`, headers, cookies, `assertRedirect`, the
  session (`assertSessionHas`, `assertSessionHasErrors`) and the guards
  (`assertAuthenticated`, `assertGuest`).
- `refreshDatabase(() => createApp(env: testEnv()))` runs each `db.test` in
  a transaction that is rolled back (Laravel's `RefreshDatabase`);
  `assertDatabaseHas` / `assertDatabaseMissing` / `assertDatabaseCount`.
  `DB.inTransaction` and
  `DB.transactionLevel()` count that transaction, as in Laravel;
  `DB.inApplicationTransaction` and `DB.applicationTransactionLevel()` do
  not ([Database](database.md#querying)). A test that ends that transaction with
  SQL of its own (`COMMIT`, also in a script; on MySQL and MariaDB a
  `CREATE TABLE` too) fails with a `StateError`, for its rows would stay.
- Fakes: `Event.fake()`, `Queue.fake()`, `Storage.fake()`, with
  `assertDispatched`, `assertPushed`, ... `refreshDatabase` takes those of
  `Event` and `Queue` out after every test, and those of `Mail`,
  `Notifications`, `Broadcast`, `Storage` and `Http` (since 1.38.0) that the
  test or a `setUp` put in; what a `setUpAll` faked stays. Without
  `refreshDatabase`, `Http.fake()` stays until `Http.factory.restore()`.
- Outages: `Storm` takes Redis, the database or an upstream away for a test
  ([below](#when-something-fails)).
- Time: `freezeTime()`, `travel(duration)`, `travelTo(time)`; domain time
  reads `Clock.now()`.
- Commands: `db.dartisan(commands, ['stock:report'])` runs a `dartisan`
  command in the test's application and asserts on its output and exit
  code (Laravel's `$this->artisan()`, [below](#commands)).
- Architecture: `expectRegistryComplete()` and lints via `dartisan lint`.
- Form requests: `expectFormRequestTyped(form, sampleInput, read: (input)
  => input.typed)` validates a sample and reads every field as its declared
  type, so a `Field<int>` whose rules let a string through fails here, not
  as a 500 in production ([Validation](validation.md#typed-input)).
  `make:request` writes one such test.

Run the suite with `dartisan test` (`--coverage` writes `coverage/`), or
with everything else a change must pass, format and analysis included,
through [`dartisan check`](dartisan.md#checking-a-change).

### A test application

`bootTestApp(createApp)` creates the application with the test environment
and boots it. `createApp` is the one in `bootstrap/app.dart`, of type
`TestAppFactory`. The environment is `testEnv()`:

- `APP_ENV=testing`
- `DB_CONNECTION=sqlite` and `DB_DATABASE=:memory:`, a fresh in-memory
  database per application
- `DB_URL=` (empty, so ignored): a `DB_URL` in `.env` does not reach the
  tests
- `SESSION_DRIVER=array` (since 1.29), sessions in memory as in Laravel's
  `phpunit.xml`, so a test of a web route needs no `sessions` table; pass
  `{'SESSION_DRIVER': 'database'}` to test the table itself

The base path is the current directory, which `dart test` sets to the
package root. Before:

```dart
setUp(() async {
  app = createApp(
    basePath: Directory.current.path,
    env: {
      'APP_ENV': 'testing',
      'APP_NAME': 'Starter',
      'DB_CONNECTION': 'sqlite',
      'DB_URL': 'sqlite::memory:',
    },
  );
  await app.boot();
  client = TestClient(app);
});
tearDown(() => app.shutdown());
```

After:

```dart
setUp(() async {
  app = await bootTestApp(createApp, env: {'APP_NAME': 'Starter'});
  client = TestClient(app);
});
tearDown(() => app.shutdown());
```

`env` values are applied after the test environment, so they can replace
it. Shutting the application down stays in the test, next to where it
starts. `tearDown(() => app.shutdown())` stays a closure: `app` is set in
`setUp`, and the tear-off `app.shutdown` would read it when `tearDown` is
called, before `setUp` ran. With `refreshDatabase`, pass `testEnv()`
yourself: `refreshDatabase(() => createApp(basePath:
Directory.current.path, env: testEnv()))`.

Since 1.29 these database settings are the ones of Laravel's
`phpunit.xml`, and a database override selects a connection as it would
in `.env` (until 1.28, `DB_URL=sqlite::memory:` turned every built-in
connection, also the one named `mysql`, into SQLite in memory):

| `env` | The tests run on |
|---|---|
| nothing about the database | SQLite in memory |
| `{'DB_DATABASE': 'database/testing.sqlite'}` | that SQLite file |
| `{'DB_CONNECTION': 'mysql', 'DB_HOST': 'db.test', 'DB_DATABASE': 'app_test'}` | that MySQL database (`pgsql`, `mariadb` alike) |
| `{'DB_CONNECTION': 'mysql'}` alone | nothing: the database name stays `:memory:`, and opening the connection throws a `ConfigException` before it reaches the server `.env` names |
| `{'DB_URL': '...'}` | the URL, applied to every built-in connection as in `.env`; `{'DB_URL': 'sqlite::memory:'}` is the behaviour of 1.28 |

Other `DB_*` values a server connection reads (`DB_PORT`,
`DB_USERNAME`, `DB_PASSWORD`) come from `.env`, `.env.testing` or the
process environment unless `env` gives them.

### Fakes

Laravel asserts on the facade (`Queue::assertPushed`). Here `Queue.fake()`
returns the fake, and the assertions are methods of what it returns; there is
no `Queue.assertPushed`:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#queue-fake -->
```dart
final jobs = Queue.fake();
await Queue.dispatch(const PublishPost(1)).onQueue('posts');
jobs.assertPushed<PublishPost>((job) => job.postId == 1);
```
<!-- /include -->

`Event.fake()`, `Mail.fake()` and `Notifications.fake()` work the same way.
They act on the application of the current scope, so call them inside
`app.run(...)` or a `db.test`. For a request of a `TestClient`:
`final jobs = await app.run(() async => Queue.fake());`, then the request,
then `jobs.assertPushed<PublishPost>()`.

## JSON paths

`assertJsonPath`, `assertJsonPathExists`, `assertJsonMissingPath`,
`assertJsonCount` and `assertJsonStructure` take a dot-notation path: each
segment is a key of an object or an index of a list (`data.items.0.id`).
`assertJsonStructure` with a path fails when nothing is there, also for an
empty structure.

As in Laravel, `assertJsonPath(path, null)` also passes when nothing is
at the path, so it does not notice a field the API stopped sending. To
pin the field, add `assertJsonPathExists`, which passes for a present
`null` and fails for a missing one; `assertJsonMissingPath` is its
opposite:

<!-- include: packages/daravel_test/test/json_path_test.dart#json-paths -->
```dart
response
    .assertJsonPathExists('data.deleted_at') // present, even when null
    .assertJsonPath('data.deleted_at', null)
    .assertJsonMissingPath('data.password'); // absent
```
<!-- /include -->

When a path leads nowhere, the failure names the segment and what was
there: `key [deleted_at] is missing at [data] (keys there: id, title)`,
`index [2] is out of range at [data.tags] (list length 2)`, `[first] is
not a list index at [items] (list length 2)`, or `[name] cannot be read at
[data.author]: it is null, not an object or a list`. It names at most 20
keys.

## Web routes: cookies, session and CSRF

Laravel's tests keep the session in memory between requests and skip CSRF.
Daravel reads the session from its cookie on every request and checks CSRF
in tests too, so a test of `web` routes behaves like a browser:
`client.browser()` keeps the cookies the application sets in a `CookieJar`
and sends them back, asks for HTML, and sends the `XSRF-TOKEN` cookie back
as the `X-XSRF-TOKEN` header on `POST`, `PUT`, `PATCH` and `DELETE`, as
Axios does, so `VerifyCsrfToken` accepts the request:

```dart
final browser = TestClient(app).browser();

(await browser.get('/login')).assertOk().assertCookie('XSRF-TOKEN');

(await browser.post('/login', form: {'email': 'ana@x.io', 'password': 'wrong'}))
    .assertRedirect('/login')
    .assertSessionHasErrors(['email'])
    .assertSessionHasInput('email', 'ana@x.io')
    .assertGuest(guard: 'web');

(await browser.post('/login', form: {'email': 'ana@x.io', 'password': 'secret'}))
    .assertRedirect('/dashboard')
    .assertAuthenticatedAs(ana, guard: 'web');

(await browser.followingRedirects().post('/logout')).assertOk().assertGuest();
```

- `browser(xsrf: false)` adds no header, to test the `419` of a missing
  token; a form that posts its `_token` field still passes.
- `followingRedirects()` follows redirects with `GET` and returns the last
  response, keeping the cookies of every hop.
- `withSession({'cart': [...]})` puts data into the session the `web`
  group starts. A browser client seeds its next request only, and the
  session then lives on in the cookie (a later `withSession` adds to it); any
  other client seeds every request.
- `withCookie(name, value)` / `withCookies` send cookies encrypted as
  `EncryptCookies` expects (Laravel's `CookieValuePrefix` with the
  application key); `withUnencryptedCookie` / `withUnencryptedCookies` send
  them as they are.
- On the response: `assertSessionHas(key, [value])` (a value, a `Matcher`
  or a `bool Function(Object?)`), `assertSessionHasAll`,
  `assertSessionMissing`, `assertSessionHasInput`, `assertSessionHasErrors`
  (a field, a list, or a map of field to message),
  `assertSessionDoesntHaveErrors`, `assertSessionHasNoErrors`;
  `assertCookie`, `assertPlainCookie`, `assertCookieExpired`,
  `assertCookieNotExpired`, `assertCookieMissing`; `assertRedirect('/path')`
  (a path and the absolute URL of the same page match) and
  `assertRedirectContains`.
- `assertAuthenticated(guard:)`, `assertGuest(guard:)` and
  `assertAuthenticatedAs(user, guard:)` read the user each guard had when
  the request ended. Laravel's guard outlives the request; here a guard
  nothing asked during the request (no `auth` middleware, no `Auth.user()`,
  no login) counts as a guest, and `assertAuthenticated` says so: assert on
  the login response or on a page behind `auth`.

The session assertions need `daravel_session`'s `web` group on the route;
`daravel_test` reads the session through the core `SessionStore` interface
and does not depend on that package. All of this works over the socket
transport too.

## Commands

`dartisan(app, commands, args)` runs a `dartisan` command in the test's
application, in this isolate (Laravel's `$this->artisan()`), and returns
its exit code and what it wrote. On `refreshDatabase`, `db.dartisan(commands,
args)` runs it inside the test's transaction, so the command sees the rows
the test inserted, `Queue.fake()` and `freezeTime()`:

```dart
import '../bootstrap/commands.dart';

final db = refreshDatabase(
  () => createApp(basePath: Directory.current.path, env: testEnv()),
);

void main() {
  db.test('stock:report names the next action', () async {
    await Product.query().create({'name': 'Tea', 'stock': 0});
    (await db.dartisan(commands, ['stock:report', '--next']))
        .assertSuccessful()
        .expectsOutput('Next: reserve Tea')
        .doesntExpectErrorOutput();
  });

  db.test('data:purge refuses without --force', () async {
    (await db.dartisan(commands, ['data:purge']))
        .assertExitCode(1)
        .expectsErrorOutputToContain('--force');
  });
}
```

- `commands` is the list of `bootstrap/commands.dart`; a built-in command
  can be added to it (`[...commands, MigrateCommand.new]`). Each command is
  given a factory that returns the test's application, booted: `withApp`
  of a `DaravelCommand` uses an application that is already booted and
  leaves it running (since 1.30), and so do `doctor`, `down` and `up`
  (`(createApp) => UpCommand(createApp: createApp)`). `dartisan(app, ...)`
  boots `app` if it is not, and never shuts it down.
- The command runs inside `app.run`. What it writes to `stdout`, to
  `stderr` and with `print` is captured; colours are left out of the
  comparisons, and so are the blanks at the end of a line. Only what runs
  in the test's isolate and zone is captured: not the output of another
  isolate or of a child process started with `inheritStdio`, and `exit()`
  ends the test run. A command that runs until it is stopped, such as
  `queue:work` or `serve`, is not tested this way: test the job or the
  route instead.
- The exit code and stderr are those of `dartisan`: a usage error (an
  option or a command that does not exist) is exit code 64 with the usage;
  a framework error (`DaravelException`), a query that failed
  (`QueryException`), a `StateError`, an `ArgumentError` or a
  `TimeoutException` is exit code 1 with `Error: ` and
  its message (and the stack trace with `--verbose` or
  `DARAVEL_DEBUG=true`). Any other exception the command throws fails the
  test with its stack trace.
- On the result: `assertExitCode(code)`, `assertSuccessful()`,
  `assertFailed()`; `expectsOutput(line)` (a whole line),
  `doesntExpectOutput([line])` (no line given: no output at all),
  `expectsOutputToContain(text)`, `doesntExpectOutputToContain(text)`;
  `expectsErrorOutput(line)`, `expectsErrorOutputToContain(text)`,
  `doesntExpectErrorOutput([line])` for stderr; `expectsTable(headers,
  rows)`, a header line and then each row, the cells set apart by blanks
  (as `Console.table` writes them) or by bars (`| a | b |`). `exitCode`,
  `output` and `errorOutput` are there for anything else. A failed
  expectation names the command and shows both outputs.

Answers to the command's questions are given before it runs, in the order
it asks them:

```dart
(await db
        .dartisan(commands, ['user:create'])
        .expectsQuestion('What is the name?', 'Ana')
        .expectsQuestion('Password?', 'secret')
        .expectsChoice('Which role?', 'admin', ['admin', 'editor'])
        .expectsConfirmation('Create Ana?', answer: true))
    .assertSuccessful()
    .expectsOutput('Created Ana.');
```

The questions are read from stdin, as `ask`, `secret`, `confirm` and
`choice` of a `DaravelCommand` read them ([dartisan](dartisan.md#your-own-commands)),
and so is a command's own `stdin.readLineSync()`; stdin is a terminal for
the command. The question asked is the prompt the command waits on: its
last line, or the line above a prompt without words (`> `). As in
Laravel, that line must be the whole question: `expectsQuestion('Name?',
...)` does not match `Last Name?`. Colours, blanks at either end and what
`ConsolePrompts` appends (a default such as ` [Ana]`, ` (yes/no) [no]`
after a confirmation) do not count. A choice's options are lines of their
own next to that prompt (an expected option, or a line with a list marker
such as `[1] admin`, `a)` or `-`: digits or a single letter number an
option), and its question may stand above them; the same words in an
earlier line do not count. A `confirm` or `choice` that asks again after
another answer is expected again (`expectsChoice` once for each time it
is asked). Reading
stdin as a stream or byte by byte fails the test: only `readLineSync()`
gets the answers. A question that was not expected, or another one, fails
the test where it is asked, even if the command catches the failure; an
expected question that was never asked fails it once the command ends. The
answers show in `output` as a terminal echoes them, a secret's excepted.
`expectsChoice` also checks that each option given was offered as a line
of its own;
`expectsConfirmation` answers `yes` or `no` (`answer: false` by default).

## In process or over a socket

`TestClient` calls `Application.handle` directly: fast, and enough for most
tests. What `dart:io` itself does to a response (default headers, `HEAD`,
`Content-Length`, compression) only shows on a real socket, so the same
tests can run through a real `ServerEngine` on a loopback port:

```bash
DARAVEL_TEST_TRANSPORT=socket dart test      # every TestClient in the suite
```

```dart
final client = TestClient(app, transport: .socket); // one client
```

The application sees the same request either way (host `localhost`, the
same JSON, form and multipart bytes), `actingAs`, `withSession` and the
session and guard assertions still work, redirects are followed only with
`followingRedirects()` and gzip bodies are not unpacked. `terminate()` of a
middleware and `request.defer` callbacks have run when the call returns, and an
error that nobody awaited fails the call if it comes before that. Two things
stay in process: `withoutExceptionHandling()` (an exception cannot cross a
socket) and headers `HttpClient` cannot send (non-ASCII values, as in fuzzing).
Under `refreshDatabase` the server runs inside the test's transaction. Running
the suite both ways in CI catches what in-process tests cannot see.

## When something fails

What does the application answer while its Redis, its database or a payment
provider is down, and does it recover without a restart? `Storm` makes them
fail in a normal test, without Docker, and undoes it when the test ends:

<!-- include: packages/daravel_redis/test/storm/guide_examples_test.dart#storm-redis -->
```dart
test('the shop goes on without its cache', () async {
  final redis = await TestRedis.start();
  final app = await bootTestApp(
    createApp,
    env: {'CACHE_STORE': 'redis', 'REDIS_URL': redis.url},
  );
  addTearDown(app.shutdown);
  final client = TestClient(app);

  final storm = await Storm.redisDown(redis);
  (await client.get('/products')).assertOk();

  await storm.end(); // Redis is back, and nobody restarted
  (await client.get('/products')).assertOk();
});
```
<!-- /include -->

`TestRedis` is a small Redis in the test's process, for the cache, its
locks, sessions, the JWT denylist and `throttle`. It answers any other
command (a queue in Redis, `Cache.tags`) with an error that names it: test
those on a real server. `Storm.redisDown(redis, outage: RedisOutage.silent)`
accepts connections and never answers, as a server that hangs does; what it
was sent runs once it is back. `RedisOutage.dropped` drops them. Set a short
`REDIS_COMMAND_TIMEOUT` for a silent one.

<!-- include: packages/daravel_redis/test/storm/guide_examples_test.dart#storm-others -->
```dart
final upstream = await Storm.hungUpstream(app, 'api.pay.test/*');
(await client.post('/checkout')).assertStatus(503);
expect(upstream.hits, 1);

Storm.slowDatabase(app, 200.milliseconds);
(await client.get('/orders')).assertOk();

Storm.exhaustedPool(app);
(await client.get('/orders')).assertStatus(503);
```
<!-- /include -->

- `Storm.slowDatabase(app, delay)` adds the delay to each statement and to
  the start of each transaction.
- `Storm.exhaustedPool(app)` lets no statement and no transaction have a
  connection, also on SQLite in memory. A transaction the application has
  begun goes on; the one of `refreshDatabase` does not count as begun.
- `Storm.hungUpstream(app, pattern)` accepts the requests of `Http` to
  those URLs and never answers, also when `Http.fake` has an answer for
  them, so what you see is the timeout your code set.

`end()` ends a storm before the test does; do it before
`assertDatabaseHas`, which would meet a full pool too. `hits` counts how
often the application met the storm, so a test that never did does not
pass by accident; it is null for a Redis that refuses connections, where
nobody counts.

## In a browser (Playwright)

`TestClient` tests the application from inside. An end-to-end suite tests
it from outside, as a browser and an HTTP client see it: the page renders
without console errors, the headers arrive, a token issued at login opens
`/api/auth/me` until logout, the sixth login in a minute answers 429.
Daravel uses [Playwright](https://playwright.dev) (Laravel has Dusk), which
needs Node.js 20+:

```bash
dartisan e2e:install            # tests/e2e: config and specs
cd tests/e2e && npm install && npx playwright install chromium
dartisan test:e2e --serve       # starts the app on a fresh database, runs the suite
```

`--serve` runs `migrate:fresh --seed` on `database/e2e.sqlite` and `serve`
on port 8000 (`--port`), and reuses a server already running there, unless `CI` is set. It
always uses that SQLite file (`E2E_DATABASE` names another one), never the
database in `.env`, so it cannot wipe tables shared with Laravel; a project
whose migrations need PostgreSQL or MySQL tests a running server with
`--url`. Against another server, a DDEV site or staging: `dartisan test:e2e
--url=https://shop.ddev.site` (local TLS certificates are accepted).
`--api` runs only the `*.api.spec.ts` specs, over HTTP without a browser;
`--ui` opens Playwright's UI mode; what follows `--` goes to Playwright
(`dartisan test:e2e -- -g login`). `dartisan make:e2e Checkout` adds
`specs/web/checkout.spec.ts`, and `--api` an API spec.

The specs share one server, so they run on one worker: its database and
its rate limits (five registrations a minute per IP in new projects) are
the real ones. The starter's suite runs in CI on every commit.

## Conformance tests

`package:daravel_test/conformance.dart` exposes Laravel 12's wire contracts
as matchers, so an application can prove it still speaks Laravel:

```dart
import 'package:daravel_test/conformance.dart';

expect(
  response.json,
  isLaravelValidationError({
    'email': ['The email field is required.'],
  }),
);
expect(response.json, isLaravelErrorBody(LaravelContract.unauthenticated));
expect(token, matches(LaravelContract.sanctumPlainTextToken));
expect(body, isLaravelLengthAwarePaginator());
```

`isLaravelLengthAwarePaginator()` checks a `paginate()` body as the
application's `COMPAT_LARAVEL_VERSION` writes it: Laravel 12 and 13 give
every link but the `...` separators a `page`, Laravel 8 to 11 do not.
Outside an application it checks Laravel 12's. Pass the version to check
another: `isLaravelLengthAwarePaginator(laravelCompat: 10)`. It also checks
`from`, `to` and `last_page`, the first, last, previous and next page URLs,
distinct page links, and which link is `active`. It expects Laravel's
default window of three pages on each side of the current one, so a
paginator built with another `onEachSide` does not match.

New projects include `test/conformance/` and `dart_test.yaml`; run them with
`dartisan test --conformance`.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `$this->actingAs($user)` | `client.actingAs(user)` | `TestClient.actingAs` |  |
| `->assertOk() / assertCreated() / assertUnprocessable()` | `.assertOk() / .assertCreated() / .assertUnprocessable()` | `TestResponse.assertUnprocessable` |  |
| `$this->artisan('stock:report', ['--next' => true])->assertExitCode(0)` | `(await db.dartisan(commands, ['stock:report', '--next'])).assertExitCode(0)` | `DatabaseTestHarness.dartisan` | In the test's application and transaction; `dartisan(app, commands, args)` without `refreshDatabase`. |
| `->expectsQuestion($q, $a) / expectsConfirmation / expectsChoice` | `.expectsQuestion(q, a) / expectsConfirmation / expectsChoice` | `PendingCommand.expectsQuestion` | Before the `await`, in the order the command asks. |
| `->expectsOutput / doesntExpectOutput / expectsOutputToContain / expectsTable / assertSuccessful` | `.expectsOutput / doesntExpectOutput / expectsOutputToContain / expectsTable / assertSuccessful` | `CommandResult.expectsTable` | After the `await`; stderr has its own (`expectsErrorOutput`). |
| `->assertJsonMissingPath('data.password')` | `.assertJsonMissingPath('data.password')` | `TestResponse.assertJsonMissingPath` | `.assertJsonPathExists('data.deleted_at')` requires a field, also a `null` one, which `assertJsonPath(path, null)` does not. |
