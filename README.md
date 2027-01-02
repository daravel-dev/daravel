<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/svg/daravel-logo-horizontal-on-dark.svg">
    <img src="docs/brand/svg/daravel-logo-horizontal-on-light.svg" alt="Daravel" height="96">
  </picture>
</p>

<p align="center">
  English · <a href="README.id.md">Bahasa Indonesia</a>
</p>

<p align="center">
  <strong>Write like Laravel. Build with Dart. Accelerated by Rust.</strong><br>
  A batteries-included web framework for Dart: your app compiles to a native bundle you copy to the server.<br>
  The Rust part is an optional native HTTP core, <a href="docs/guide/deployment.md#daravels-own-core">experimental and one setting away</a>.
</p>

<p align="center">
  <a href="https://daravel.dev"><img src="https://img.shields.io/badge/website-daravel.dev-0175C2" alt="Website"></a>
  <a href="https://github.com/daravel-dev/daravel/actions/workflows/ci.yml"><img src="https://github.com/daravel-dev/daravel/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://dart.dev"><img src="https://img.shields.io/badge/Dart-%5E3.14-0175C2?logo=dart&logoColor=white" alt="Dart ^3.14"></a>
  <a href="https://dart.dev/tools/dart-build"><img src="https://img.shields.io/badge/AOT-native%20bundle-16A34A" alt="AOT native bundle"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT"></a>
  <a href="https://pub.dev/packages/daravel"><img src="https://img.shields.io/pub/v/daravel?include_prereleases&label=pub.dev" alt="pub.dev version"></a>
  <a href="https://pub.dev/publishers/framework.daravel.dev"><img src="https://img.shields.io/pub/publisher/daravel" alt="pub.dev publisher"></a>
  <a href="https://github.com/sponsors/daravel-dev"><img src="https://img.shields.io/badge/Sponsor-@daravel--dev-ea4aaa?logo=github-sponsors&logoColor=white" alt="Sponsor daravel-dev"></a>
</p>

<p align="center">
  <a href="https://daravel.dev">Website</a> ·
  <a href="#about-daravel">About</a> ·
  <a href="#why-daravel">Why Daravel</a> ·
  <a href="#features">Features</a> ·
  <a href="#laravel--daravel-at-a-glance">Laravel ↔ Daravel</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#project-structure">Structure</a> ·
  <a href="#dartisan-cli">dartisan</a> ·
  <a href="https://daravel.dev">Docs</a> ·
  <a href="#roadmap">Roadmap</a> ·
  <a href="#design-process">Design</a> ·
  <a href="#brand">Brand</a>
</p>

---

## About Daravel

Expressive routes, typed form requests, an Eloquent-style ORM, Sanctum tokens, queues, WebSockets
and MCP servers, written in plain Dart and compiled ahead of time to a self-contained native bundle.
It starts in about 11 ms, hot-reloads while you develop, runs side by side with your existing
Laravel database, and scales across every CPU core on a single server before you add Redis,
switching to `daravel_redis` when you scale horizontally across nodes.

> This README describes `main`. With 1.38.0 a request costs less work than with 1.37, a server goes on
> answering in a storm of requests, jobs outlast a database or Redis that is away for a moment,
> settings that cannot be right are named at the start, and `dartisan down` holds the queue workers
> and the scheduler too ([roadmap](#roadmap)). To upgrade from 1.37, name `^1.38.0` for `daravel` and
> for every other Daravel package the application uses, and read
> [Upgrading to 1.38](docs/guide/upgrading.md) first: it says what to look for in queued mailables, in
> deploy scripts and in `.env`.

> [!TIP]
> **Give your coding agent the Daravel docs.** The guide is an MCP server at
> `https://mcp.daravel.dev/mcp`: free, no account, read-only, in English and Indonesian, the latest guide, from the main branch. In Claude Code:
> `claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp`. Other clients
> take the URL as a remote (Streamable HTTP) server; [mcp.daravel.dev](https://mcp.daravel.dev)
> shows the rest. Inside a project, `dartisan mcp:serve` is the local counterpart that also
> knows the project itself.

Backend teams have traditionally had to choose between two extremes: **dynamic frameworks** like
Laravel on PHP (unmatched developer ergonomics and batteries included, at the cost of
runtime-only type errors, PHP-FPM per-request overhead, and workers held by long-lived streams) or
**systems web stacks** in Rust and Go (single-binary speed and small memory footprints, at the
cost of borrow-checker ceremony, slow compile cycles, or boilerplate-heavy ecosystems assembled
by hand).

**Daravel sits at the peak between them.** Built on Dart 3.14, it keeps Laravel's vocabulary,
directory structure and wire and database contracts, and adds sound static types from the route
to the database, stateful hot reload in development, and a self-contained AOT native bundle in
production, with no runtime to install.

| Dimension | Dynamic web (PHP / Laravel) | **Daravel (Dart AOT)** | Systems web (Rust / Go) |
| :-- | :-- | :-- | :-- |
| **Syntax and ergonomics** | Expressive, concise, batteries included | **Expressive Laravel-fluent API, no ceremony** | Lifetimes and trait bounds (Rust) or repetitive boilerplate (Go) |
| **Type safety** | Dynamic; static analysis is opt-in | **Sound compile-time types from the route to the column** | Strict compile-time types |
| **Feedback loop** | Refresh on save, no compile check | **Stateful VM hot reload; live IDE lints with the analyzer plugin (1.28)** | Recompile and restart after each change |
| **Deployment artifact** | Source tree, PHP runtime, PHP-FPM or Octane | **One AOT native bundle (about 11 ms to the first response, about 23 MB idle)** | One native binary |
| **Cores and shared state** | Shared-nothing processes; locks and limits live in an outside store (the database by default, or Redis) | **Worker isolates on one port with a built-in leased coordinator on one server, `daravel_redis` across nodes; no data races, no borrow checker** | Shared memory on one node too (`DashMap`, `Moka`), behind `Arc`/`RwLock` and `Send + Sync + 'static` |
| **SSE and AI streaming** | A long stream holds an FPM worker | **Non-blocking `async*` streams; MCP servers with `daravel_mcp` (1.28)** | Native async streams; MCP through a separate SDK |
| **Next to Laravel** | Native | **Locked wire and database parity (Sanctum, `$2y$`, `Crypt`, queue tables)** | Re-implemented by hand |

> **Status.** Daravel is stable since `1.0.0`; the current release is
> `<!-- release -->1.38.0<!-- /release -->`, published on
> [pub.dev](https://pub.dev/packages/daravel) by the verified publisher
> `framework.daravel.dev`. Daravel stays on `1.x`: a patch release never breaks code, and a
> breaking change to the Dart API comes only in a minor release, with an upgrade note and a
> `dart fix` where the change is mechanical; the Laravel-facing formats are locked by the
> conformance suite.

## Why Daravel?

<p align="center"><img src="docs/brand/svg/daravel-runtime.svg" alt="Node graph of the Daravel runtime. Clients reach a reverse proxy over HTTPS; the proxy forwards HTTP to port 8000, which every worker isolate binds with shared: true, so the operating system hands each connection to one worker. Each worker runs the router, middleware and handler, gives every request a Zone scope for the Auth, DB, Cache and Log facades and DB.transaction, and opens its own database connections. In the main isolate, the supervisor spawns, respawns, drains and restarts the workers, and the coordinator keeps fixed-window rate limits, the values and locks of the process cache store, the JWT denylist, merged metrics, broadcast fan-out and presence members for every worker. Redis or the database is optional, for several servers or --processes." width="100%"></p>

*Every worker binds port 8000 with `shared: true`, so the operating system, not the supervisor,
hands each connection to a worker. The supervisor and the coordinator share the main isolate; with
`--processes=P`, each of the P processes has a coordinator of its own.*

1. **One native bundle.** `dartisan build` compiles the application ahead of time into machine
   code, with SQLite bundled by a build hook. The server needs no Dart SDK, PHP-FPM or Node.js
   runtime, and no source code. It answers its first request about 11 ms after starting, and
   worker isolates share the compiled code: about 23 MB of idle memory with one worker, 25 MB
   with four.
2. **No reflection, no code generation step.** `dart:mirrors` does not exist in AOT binaries, and
   Daravel does not need `build_runner` either. `dartisan make:*` and `model:sync` write plain Dart
   into explicit registries and accessor regions, so the compiler sees exactly the code you read.
3. **Every core on one port, before you need Redis.** `serve --isolates=N` runs a supervisor that
   respawns crashed workers, stops on a crash loop and drains in-flight requests on `SIGTERM`. A
   coordinator in the supervisor's isolate keeps Laravel-style fixed-window rate limits, and the
   locks and values of the `process` cache store, correct across workers; local leases keep
   throttled routes off the coordinator's hot path.
   That state is one server's: across several servers or containers, the same stores move to
   `daravel_redis` or the database.
4. **Request state stays in its request.** Every request, job and command runs in its own `Zone`
   scope, and facades (`Auth`, `DB`, `Cache`, `Log`) resolve from it. `DB.transaction` is
   zone-aware too: nested calls become savepoints, queued jobs and `dispatchAfterCommit` events
   wait for the outer commit and are dropped on rollback, and on SQLite other requests wait for an
   open transaction instead of running inside it.
5. **Runs next to Laravel on the same database.** `$2y$` bcrypt hashes, `Crypt` payloads
   (AES-256-CBC or GCM, with `APP_PREVIOUS_KEYS` rotation), Sanctum personal access tokens,
   422 and paginator JSON, resources and the `migrations`, `cache`, `jobs` and `failed_jobs`
   tables are Laravel 12's, and Daravel's queue workers leave Laravel's jobs alone. This works on
   SQLite, PostgreSQL, MySQL and MariaDB, and is locked by a conformance suite.
   Move an application [endpoint by endpoint](docs/guide/migrating-from-laravel.md).
6. **Routes that document themselves.** `.validates(StoreUserRequest())`, `.rules({...})` and
   `.returns(UserResource.schema, shape: .paginated)` make the kernel answer 403/422 before your
   handler runs, fill `request.validated()`, and feed `dartisan openapi:generate`, which turns
   the same Laravel rules (`required|email|max:255`, `items.*.id`, `confirmed`) into OpenAPI 3.1.
7. **Guard rails included.** Password hashing (bcrypt, Argon2id, PBKDF2) runs in compute isolates,
   so login spikes do not block the event loop. `dartisan lint` rejects SQL string interpolation,
   `dart:mirrors`, `print` and mutable statics in application code, and classes left out of a
   registry. A security regression suite and the conformance suite run in CI.

Measured, not claimed: [`bench/`](bench/README.md) builds the servers AOT and reports every
scenario relative to a plain `dart:io` server in the same run. The numbers above are the
medians of three runs of the benchmark workflow (31 December 2026, 1.36.2) on 4-CPU GitHub Actions
Linux runners, where the load generator shares the machine. There Daravel's `GET /ping` reaches
105% of plain `dart:io` throughput with one isolate and 113% with four (the runs gave 82% to 105%
and 97% to 129%), and on the native engine 2.8 and 2.0 times it. The
[benchmarks page](docs/guide/benchmarks.md) sets both engines beside Laravel, classic and on
Octane, Laravel Go and Laravel Rust, with databases in the path.

## Features

| Area | What you get today |
| :-- | :-- |
| **Foundation** | Service container with singleton/scoped/transient lifetimes, deferred providers, `.env` + `.env.{APP_ENV}`, typed config sections, boot-time config validation |
| **HTTP** | Middleware pipeline with aliases, groups and priority; trusted proxies, CORS, security headers, body limits, request ids, per-route timeouts, `defer()`, terminable middleware |
| **Routing** | Radix router, constraints, optional params, groups, resources, route model binding, named routes, signed URLs |
| **Validation** | ~50 rules with Laravel presence semantics, wildcards (`items.*.id`), `FormRequest`, Laravel-12 422 payloads, `en`/`id` messages |
| **Database** | Query builder for SQLite, PostgreSQL and MySQL grammars; length-aware, simple and cursor pagination; savepoints; retries; after-commit callbacks |
| **ORM** | Hybrid Active Record: casts, accessors/mutators, scopes, soft deletes, observers, eager loading, `HasOne/HasMany/BelongsTo/BelongsToMany/HasManyThrough` |
| **Schema** | Create and alter tables, foreign keys, SQLite table rebuilds, `migrate:fresh`, seeders, model factories with a built-in faker |
| **Auth** | Argon2id/bcrypt/PBKDF2 hashing off the event loop, AES-256 `Crypt`, Sanctum-compatible tokens, JWT (HS256/EdDSA), multi-guard `auth:token,jwt`, Gate & Policies, `can:` middleware |
| **Concurrency** | Supervisor + workers sharing one port, readiness barrier, respawn with crash-loop detection, a coordinator in the main isolate for process-wide state |
| **Cache & limits** | Memory (LRU), process, file and database stores; `remember` with stampede protection, `flexible`, atomic locks; Laravel-style fixed-window rate limiter (shared by every worker, with adaptive local leases) and `throttle:` |
| **Realtime** | Laravel Echo over the Pusher protocol as Laravel Reverb (public, private and presence channels, whispers), `ShouldBroadcast`, broadcasting through a Reverb or Pusher Channels, SSE and WebSocket routes |
| **Queue & schedule** | Events with queued listeners, jobs with retries, backoff, timeouts, unique jobs and middleware; sync/memory/database drivers; cron scheduler with overlap protection |
| **API & files** | `JsonResource` with conditional attributes and Laravel `data/links/meta` collections; local/public/memory disks with `Storage.fake()` |
| **Observability** | Channel-based structured logging with request context and secret redaction, Prometheus `/metrics` merged across workers, `/up` and `/up/ready` health probes |
| **Testing** | `TestClient` with `actingAs` and 30+ fluent assertions, `refreshDatabase` (migrate once, roll back every test), database assertions, `Event/Queue/Storage` fakes, `Log.spy()`, time travel via `Clock` |
| **Quality** | `daravel_lints` (no reflection, no `print`, no mutable statics in `lib/app`, no SQL interpolation, unregistered classes) and architecture checks for apps and for the framework's own module graph |
| **Laravel conformance** | Locked Laravel 12 wire and storage formats (errors, pagination, resources, Sanctum tokens, bcrypt, `Crypt`, shared tables), a machine-checked `parity.yaml`, and conformance matchers for your own tests |
| **Security & performance** | A security regression suite (injection, spoofing, JWT, traversal, ReDoS, fuzzing, timing) and a benchmark harness with a nightly regression gate |

## Laravel ↔ Daravel at a glance

Daravel keeps Laravel's names and semantics and adapts only the syntax to Dart. Every Dart cell
below is compiled and run by the test suite, which fails when a cell differs from the code it ran.
The cells show `main`: the typed names (`User.cols`, `User.rels`, `createWith`, `Mw.*`,
`postValidated` with its typed input) and `daravel_mcp` are new in 1.28.0. Column names, relation
paths, the `Mw.*` middleware and the fields of a request are checked by the compiler: a misspelt
one does not compile. The names that stay strings (`'roles'` in `sync`, the limiter `'posts'`) are
checked when they are used.

<table>
<tr>
<th width="50%">Laravel (PHP)</th>
<th width="50%">Daravel (Dart)</th>
</tr>
<tr>
<td>

```php
// bootstrap/app.php
return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(api: __DIR__.'/../routes/api.php', health: '/up')
    ->withMiddleware(fn (Middleware $m) => $m->append(RequestId::class))
    ->withSchedule(fn (Schedule $s) => $s->job(new PruneTokens)->daily())
    ->create();
```

</td>
<td>

```dart
// bootstrap/app.dart
Application createApp() =>
    Application.configure(basePath: '.')
        .withRouting(api: apiRoutes, health: '/up')
        .withMiddleware((m) => m.use(const [RequestIdMiddleware()]))
        .withSchedule((s) => s.job(const PruneTokens()).daily())
        .create();
```

</td>
</tr>
<tr>
<td>

```php
Route::post('/posts', [PostController::class, 'store'])
    ->middleware(['auth', 'throttle:posts']);

public function store(StorePostRequest $request)
{
    $post = Post::create($request->validated());

    return new PostResource($post); // 201 Created
}
```

</td>
<td>

```dart
router
    .postValidated('/posts', const StorePostRequest(), posts.store)
    .middleware([Mw.auth(), Mw.throttle('posts')])
    .returns(PostResource.schema, name: 'Post');

Future<Object?> store(Request request, StorePostInput data) async {
  final post = await Post.createWith(title: data.title, body: data.body);

  return PostResource(post); // 201 Created
}
```

</td>
</tr>
<tr>
<td>

```php
$users = User::with('posts.comments')
    ->withCount('posts')
    ->where('active', true)
    ->paginate();

$user->roles()->sync([2, 3]);
```

</td>
<td>

```dart
final users = await User.query()
    .with_([User.rels.posts.comments])
    .withCount(User.rels.posts)
    .where(User.cols.active.eq(true))
    .paginate();

await user.sync('roles', [2, 3]);
```

</td>
</tr>
<tr>
<td>

```php
DB::transaction(function () use ($data, $user) {
    $order = Order::create([
        'total' => $data['total'],
        'user_id' => $user->id,
    ]);

    // Dispatched after the outer commit.
    SendReceipt::dispatch($order->id)
        ->onQueue('emails')
        ->afterCommit();
});
```

</td>
<td>

```dart
await DB.transaction(() async {
  final order = await Order.createWith(total: data.total, userId: user.id);

  // Dispatched after the outer commit.
  await Queue.dispatch(SendReceipt(order.id)).onQueue('emails');
});
```

</td>
</tr>
<tr>
<td>

```php
class SendWelcomeEmail implements ShouldQueue
{
    use Queueable;

    public $tries = 3;
    public $backoff = [10, 60];

    public function __construct(public User $user) {}

    public function handle(): void
    {
        // ...
    }
}

SendWelcomeEmail::dispatch($user)->onQueue('emails');
```

</td>
<td>

```dart
final class SendWelcomeEmail extends Job {
  const SendWelcomeEmail(this.userId);

  final int userId;

  @override
  String get jobName => 'send-welcome-email';

  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => [10.seconds, 60.seconds];

  @override
  Map<String, Object?> toJson() => {'user_id': userId};

  @override
  Future<void> handle(JobContext ctx) async {
    // ...
  }
}

await Queue.dispatch(SendWelcomeEmail(user.id)).onQueue('emails');
```

</td>
</tr>
<tr>
<td>

```php
$stats = Cache::remember('stats', 60, fn () => Stats::compute());

Cache::lock('report', 10)->block(5, fn () => Report::build());

Route::get('/search', [SearchController::class, 'index'])
    ->middleware('throttle:60,1');
```

</td>
<td>

```dart
final stats = await Cache.remember('stats', 60.seconds, Stats.compute);

await Cache.lock('report').block(5.seconds, Report.build);

router.get('/search', search.index).middleware([
  Mw.throttleLimit(maxAttempts: 60),
]);
```

</td>
</tr>
<tr>
<td>

```php
Queue::fake();

$this->actingAs($user)
    ->postJson('/api/posts', ['title' => 'Hello', 'body' => 'World'])
    ->assertCreated()
    ->assertJsonPath('data.title', 'Hello');

Queue::assertPushed(PublishPost::class);
```

</td>
<td>

```dart
final queue = Queue.fake();

(await client
        .actingAs(user)
        .post('/api/posts', json: {'title': 'Hello', 'body': 'World'}))
    .assertCreated()
    .assertJsonPath('data.title', 'Hello');

queue.assertPushed<PublishPost>();
```

</td>
</tr>
<tr>
<td>

```php
// laravel/mcp
#[Name('search_products')]
#[Description('Finds products by name.')]
#[IsReadOnly]
#[IsIdempotent]
class SearchProducts extends Tool
{
    public function schema(JsonSchema $schema): array
    {
        return [
            'query' => $schema->string()->required(),
            'in_stock' => $schema->boolean(),
        ];
    }

    public function handle(Request $request): ResponseFactory
    {
        $input = $request->validate([
            'query' => 'required|string|max:100',
            'in_stock' => 'boolean',
        ]);

        $products = Product::query()
            ->whereLike('name', "%{$input['query']}%")
            ->when(
                $input['in_stock'] ?? false,
                fn ($query) => $query->where('stock', '>', 0),
            )
            ->get(['sku', 'name']);

        return Response::structured([
            'products' => $products->toArray(),
        ]);
    }
}
```

</td>
<td>

```dart
final class SearchProducts extends McpServerTool {
  @override
  String get name => 'search_products';

  @override
  String get description => 'Finds products by name.';

  @override
  Map<String, Object> get rules => {
    'query': Rules.required().string().max(100),
    'in_stock': Rules.boolean(),
  };

  @override
  McpToolAnnotations get annotations =>
      const McpToolAnnotations(readOnlyHint: true, idempotentHint: true);

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final query = input.string('query').toLowerCase();
    final inStock = input.maybeBoolean('in_stock') ?? false;
    return {
      'products': [
        for (final p in _products)
          if (p.name.toLowerCase().contains(query) && (!inStock || p.stock > 0))
            {'sku': p.sku, 'name': p.name},
      ],
    };
  }
}
```

</td>
</tr>
</table>

## Quick start

Requires the [Dart SDK](https://dart.dev/get-dart) `^3.14` (Flutter 3.50+). No system SQLite is
needed: `package:sqlite3` downloads a hash-verified SQLite build through a build hook and bundles
it with the app (set `hooks: user_defines: sqlite3: source: system` in `pubspec.yaml` to use the
OS library instead).

Create an application with the CLI from pub.dev:

```bash
dart pub global activate dartisan_cli
dartisan new blog                             # api template; --template=minimal for less
cd blog
dart run bin/dartisan.dart migrate --seed
dart run bin/dartisan.dart serve --watch
```

Or work on the framework itself and run the starter app from a clone:

```bash
git clone https://github.com/daravel-dev/daravel.git
cd daravel
dart pub get                                  # resolves the whole workspace

cd apps/daravel_starter
cp .env.example .env
dart run bin/dartisan.dart key:generate       # writes APP_KEY to .env
dart run bin/dartisan.dart migrate --seed     # users, tokens, cache and jobs tables
dart run bin/dartisan.dart serve --watch      # http://127.0.0.1:8000 with hot reload
```

```bash
curl http://127.0.0.1:8000/up                 # liveness
curl http://127.0.0.1:8000/up/ready           # {"status":"ok","checks":{"database":…,"cache":…}}
curl -X POST http://127.0.0.1:8000/api/auth/register \
     -H 'content-type: application/json' \
     -d '{"name":"Ana","email":"ana@example.com","password":"secret-123","password_confirmation":"secret-123"}'
```

Or start a fresh application from the clone. Run from a clone, `dartisan new` stops and names
where the framework can come from, since the clone's templates can use APIs that pub.dev does
not have yet: `--path-deps` depends on this clone's packages, `--path` on another checkout,
`--source=git` on this repository through git, and `--source=pub` on pub.dev:

```bash
dart run packages/dartisan_cli/bin/dartisan.dart new ../blog --path-deps
cd ../blog
dart run bin/dartisan.dart migrate --seed
dart run bin/dartisan.dart serve --watch
```

Serve on every core and process background work:

```bash
dart run bin/dartisan.dart serve --isolates=4           # supervisor + 4 workers on one port
dart run bin/dartisan.dart queue:work --queue=emails,default
dart run bin/dartisan.dart schedule:work
```

Ship it as a native bundle (`bin/server` plus the bundled SQLite in `lib/`; deploy the directory):

```bash
dart run bin/dartisan.dart build                   # = dart build cli -t bin/server.dart -o build/server
APP_ISOLATES=4 METRICS_ENABLED=true ./build/server/bundle/bin/server
dart run tool/smoke.dart                           # boots the bundle and probes it
dart run bin/dartisan.dart build --docker          # multi-stage Dockerfile, no libsqlite3 needed
```

## Project structure

The starter application mirrors the Laravel 12 layout, so a Laravel developer is never lost:

```text
apps/daravel_starter/
├── bin/
│   ├── server.dart              # HTTP entrypoint (compiles to the native bundle)
│   └── dartisan.dart            # project-bound CLI
├── bootstrap/
│   ├── app.dart                 # Application.configure(...): routing, auth, events, schedule
│   ├── migrations.dart          # explicit registries maintained by `dartisan make:*`
│   ├── seeders.dart
│   ├── jobs.dart
│   ├── policies.dart            # registerPolicies(gate)
│   ├── listeners.dart           # registerListeners(events)
│   └── commands.dart            # custom dartisan commands
├── routes/
│   ├── api.dart                 # mounted under /api
│   ├── web.dart
│   └── console.dart             # scheduled tasks
├── lib/app/
│   ├── console/commands/        # custom dartisan commands
│   ├── events/                  # plain event classes
│   ├── http/controllers/        # controllers are plain classes; handlers are method tear-offs
│   ├── http/requests/           # FormRequests
│   ├── http/resources/          # JsonResources
│   ├── jobs/                    # queued jobs
│   ├── listeners/               # event listeners
│   ├── models/                  # Hybrid Active Record models
│   └── policies/                # authorization policies
├── database/
│   ├── migrations/              # m_<timestamp>_<name>.dart
│   ├── factories/
│   └── seeders/
├── test/
│   ├── feature/                 # TestClient and refreshDatabase tests (in-memory SQLite)
│   └── architecture_test.dart   # lints, registry completeness, import rules
└── tool/smoke.dart              # AOT bundle smoke test used by CI
```

The monorepo is a Dart pub workspace:

| Package | Purpose |
| :-- | :-- |
| [`packages/daravel`](packages/daravel) | Framework core |
| [`packages/daravel_test`](packages/daravel_test) | Testing toolkit: `TestClient`, assertions, `refreshDatabase`, time travel, architecture helpers |
| [`packages/daravel_lints`](packages/daravel_lints) | AST-based lint rules and registry checks, run by `dartisan lint` and in tests |
| [`packages/daravel_lints_plugin`](packages/daravel_lints_plugin) | The `daravel_lints` rules in the editor and in `dart analyze`, as an analysis server plugin |
| [`packages/dartisan_cli`](packages/dartisan_cli) | The `dartisan` command-line interface and code generators |
| [`packages/daravel_mysql`](packages/daravel_mysql) | MySQL and MariaDB driver |
| [`packages/daravel_permission`](packages/daravel_permission) | Roles and permissions on spatie/laravel-permission's tables |
| [`packages/daravel_session`](packages/daravel_session) | Laravel-compatible sessions (file or `sessions` table), encrypted cookies and CSRF protection |
| [`packages/daravel_activitylog`](packages/daravel_activitylog) | Model change history and an activity log on spatie/laravel-activitylog's table |
| [`packages/daravel_excel`](packages/daravel_excel) | Excel and CSV exports and imports with Laravel Excel's concerns, streamed with constant memory |
| [`packages/daravel_log_viewer`](packages/daravel_log_viewer) | A log viewer page: files read from their end, filters, live tail, secrets masked |
| [`packages/daravel_pulse`](packages/daravel_pulse) | A dashboard after Laravel Pulse: requests, slow requests and queries, exceptions, queues, across every isolate |
| [`packages/daravel_reverb`](packages/daravel_reverb) | The Pusher server in a process of its own after Laravel Reverb: `reverb:start`, several applications, spread restarts, stats per isolate |
| [`packages/daravel_reverb_client`](packages/daravel_reverb_client) | A Pusher client after Laravel Echo for Dart and Flutter (VM, mobile, desktop, web), for Laravel Reverb and Daravel |
| [`packages/daravel_payments`](packages/daravel_payments) | Midtrans, Xendit and Stripe behind one API; webhooks verified, applied once, amounts checked |
| [`packages/daravel_medialibrary`](packages/daravel_medialibrary) | Files and images attached to models on spatie/laravel-medialibrary's media table, conversions in pure Dart |
| [`packages/daravel_teorion`](packages/daravel_teorion) | Request-driven query filters, laravel-teorion's format |
| [`packages/daravel_livekit`](packages/daravel_livekit) | LiveKit server SDK: access tokens, rooms, verified webhooks |
| [`packages/daravel_google`](packages/daravel_google) | Google: OAuth tokens with refresh, service accounts, Calendar events with Meet links |
| [`packages/daravel_teobiefy`](packages/daravel_teobiefy) | Encrypted API payloads compatible with teobiefy's protocol v1 on Laravel |
| [`packages/daravel_s3`](packages/daravel_s3) | S3, Cloudflare R2 and MinIO storage disk: pure Dart SigV4, multipart streaming, presigned URLs |
| [`packages/daravel_scout`](packages/daravel_scout) | Laravel Scout on the database: `LIKE`, full text, and semantic and hybrid search on pgvector or MariaDB |
| [`packages/daravel_mcp`](packages/daravel_mcp) | Model Context Protocol servers (`laravel/mcp`): tools validated by rules, resources, templates and prompts over Streamable HTTP and stdio |
| [`packages/daravel_redis`](packages/daravel_redis) | Redis and Valkey for several servers: cache, locks, rate limits, queues, broadcasting |
| [`packages/daravel_sqlite`](packages/daravel_sqlite) | SQLite driver package (`db:install sqlite`) |
| [`packages/daravel_postgres`](packages/daravel_postgres) | PostgreSQL driver package (`db:install pgsql`) |
| [`packages/daravel_native`](packages/daravel_native) | Experimental: a native HTTP engine (`DARAVEL_ENGINE=native`), for use behind a reverse proxy, without WebSockets where it runs on `relic_native`; `dart:io` stays the default |
| [`apps/daravel_starter`](apps/daravel_starter) | Reference application and end-to-end tests |
| [`apps/virtual_classroom`](apps/virtual_classroom) | Example application: scheduled lessons in LiveKit rooms, Google Calendar invitations, roles, query filters, activity log |
| [`apps/websocket_demo`](apps/websocket_demo) | Example application: a chat with rooms over WebSockets and `Broadcast`, an echo socket, and an HTTP endpoint that pushes to the sockets |
| [`apps/cat_exam_demo`](apps/cat_exam_demo) | Example application: a computer-assisted test with a device lock per candidate, autosaved answers, a server-side timer, instant scoring and ranking, in English and Indonesian |
| [`apps/mcp_demo`](apps/mcp_demo) | Example application: a public stateless MCP knowledge server and a token-protected workspace server with validated tools, policies, transactions, progress, resources and prompts |

The packages published on pub.dev ([`daravel`](https://pub.dev/packages/daravel),
[`dartisan_cli`](https://pub.dev/packages/dartisan_cli),
[`daravel_test`](https://pub.dev/packages/daravel_test),
[`daravel_lints`](https://pub.dev/packages/daravel_lints),
[`daravel_lints_plugin`](https://pub.dev/packages/daravel_lints_plugin),
[`daravel_mysql`](https://pub.dev/packages/daravel_mysql),
[`daravel_permission`](https://pub.dev/packages/daravel_permission),
[`daravel_session`](https://pub.dev/packages/daravel_session),
[`daravel_activitylog`](https://pub.dev/packages/daravel_activitylog),
[`daravel_excel`](https://pub.dev/packages/daravel_excel),
[`daravel_log_viewer`](https://pub.dev/packages/daravel_log_viewer),
[`daravel_pulse`](https://pub.dev/packages/daravel_pulse),
[`daravel_payments`](https://pub.dev/packages/daravel_payments),
[`daravel_medialibrary`](https://pub.dev/packages/daravel_medialibrary),
[`daravel_redis`](https://pub.dev/packages/daravel_redis),
[`daravel_teorion`](https://pub.dev/packages/daravel_teorion),
[`daravel_livekit`](https://pub.dev/packages/daravel_livekit),
[`daravel_google`](https://pub.dev/packages/daravel_google),
[`daravel_teobiefy`](https://pub.dev/packages/daravel_teobiefy),
[`daravel_s3`](https://pub.dev/packages/daravel_s3),
[`daravel_scout`](https://pub.dev/packages/daravel_scout),
[`daravel_mcp`](https://pub.dev/packages/daravel_mcp),
[`daravel_horizon`](https://pub.dev/packages/daravel_horizon),
[`daravel_reverb`](https://pub.dev/packages/daravel_reverb),
[`daravel_reverb_client`](https://pub.dev/packages/daravel_reverb_client),
[`daravel_sqlite`](https://pub.dev/packages/daravel_sqlite),
[`daravel_postgres`](https://pub.dev/packages/daravel_postgres)) are released together
under one version by the verified publisher
[`framework.daravel.dev`](https://pub.dev/publishers/framework.daravel.dev);
only packages from that publisher belong to this project. pub.dev also tags
them as Flutter-compatible because they are plain Dart, but Daravel is a
server framework for Linux, macOS and Windows; `daravel_reverb_client` is
the one package meant for Flutter apps as well.

## dartisan CLI

On a terminal, `dartisan` opens with a short banner and the commands grouped
like `php artisan list` (plain usage text when piped or in CI; `--no-color`
or `NO_COLOR` for no colour):

```text
 _| _. ._|_ o _  _. ._
(_|(_|| |_ |_> (_|| |   Daravel <version> · Dart <sdk> · <os>
                        Made with the help of our sponsors ♥ github.com/sponsors/daravel-dev
```

| Group | Commands |
| :-- | :-- |
| Project | `new <name> [--template=api\|minimal] [--path] [--git]`, `about`, `doctor [--production]`, `key:generate [--show] [--force]`, `stub:publish`, `env:encrypt`, `env:decrypt`, `env:obfuscate`, `adopt <laravel-path> [--check]`, `down [--secret] [--retry]`, `up`, `tinker "<expr>"` |
| Serve & build | `serve [--host] [--port] [--isolates] [--watch] [--embed-queue] [--embed-scheduler]`, `build [--output] [--with-cli] [--docker] [--no-sqlite]`, `test [--conformance] [--security] [--coverage]`, `route:list [--path] [--method] [--name] [--json]`, `openapi:generate`, `lint [--json]`, `mcp:serve [--allow-write]`, `mcp:install`, `coordinator:stats` |
| Database | `migrate [--seed]`, `migrate:status`, `migrate:rollback [--step]`, `migrate:reset`, `migrate:fresh [--seed] [--force]`, `db:seed [--class] [--all]`, `model:sync [Model] [--dry-run]`, `model:show <Model> [--json]`, `db:show`, `db:table <table> [--limit]` |
| Generators | `make:model [-m -f -s -c -p -r --api --all]`, `make:migration`, `make:seeder`, `make:factory`, `make:controller [--api --resource --model]`, `make:request`, `make:middleware`, `make:job`, `make:policy`, `make:event`, `make:listener [--event]`, `make:resource`, `make:rule`, `make:observer`, `make:provider`, `make:command`, `make:test [--unit]` |
| Queue | `queue:work [--queue --tries --backoff --timeout --max-jobs --once --force]`, `queue:failed`, `queue:retry`, `queue:forget`, `queue:flush`, `queue:clear`, `queue:restart` |
| Schedule | `schedule:run`, `schedule:work`, `schedule:list` |
| Cache & files | `cache:clear [store]`, `storage:link`, `static:hash` |

Generators update the registries in `bootstrap/` (migrations, seeders, jobs, policies, listeners
and custom commands) through marked regions, so a new class is wired up the moment it is created.
Every template can be customised after `stub:publish`:

```bash
dart run bin/dartisan.dart make:model Post --all --api
```

```text
created lib/app/models/post.dart
created database/migrations/m_2026_10_24_090507_create_posts_table.dart
updated bootstrap/migrations.dart
created database/factories/post_factory.dart
created database/seeders/post_seeder.dart
updated bootstrap/seeders.dart
created lib/app/http/controllers/post_controller.dart
created lib/app/policies/post_policy.dart
updated bootstrap/policies.dart
created lib/app/http/resources/post_resource.dart
```

## Architecture in brief

- **Container + Zone scopes.** `Container.runScoped('request', …)` stores the scope in a child
  `Zone`; facades resolve the zone container first and fall back to the per-isolate root, so
  `DB`, `Auth`, `Cache` and `Log` work in requests, jobs, commands and tests alike.
- **Request lifecycle.** Global middleware → radix-tree routing → route model binding → route
  middleware → handler → automatic response conversion, then a terminate phase after the response
  is written. `404`, `405` (with `Allow`), `HEAD` and `OPTIONS` behave exactly like Laravel.
- **State scopes ([Architecture](docs/guide/architecture.md#concurrency)).** Every store declares `isolate`, `process` or `cluster` scope. Rate
  limits default to `process` and are served by the coordinator in the main isolate, so
  `throttle:60,1` means 60 per minute for the whole server, not 60 per worker. Locks and cached values are
  those of their cache store: each worker's own on the default `memory` store, the server's
  on `process`, every server's on `database` or Redis.
- **Zone-aware transactions.** `DB.transaction(() async { … })` puts the transaction executor in
  the zone. Queued jobs and `dispatchAfterCommit` events wait for the commit and are dropped on
  rollback, including nested savepoints.
- **Secure by default.** Parameterised SQL only, hashing in compute isolates, constant-time secret
  comparison, downgrade-resistant hash verification, log redaction, trusted-proxy-aware client IPs.

## Roadmap

| Stage | Scope | State |
| :-- | :-- | :-- |
| **0 & 1** | Core foundation, HTTP hardening, radix router, validation, SQLite/PostgreSQL/MySQL query builder & ORM, migrations/factories, Sanctum/JWT/Gate auth, multi-isolate supervisor & coordinator, events/queues/scheduler, OpenAPI 3.1, CLI generators, conformance & security suites → **1.0.0** | ✅ done |
| **1.x** | Localization, feature flags, SSE & WebSockets, `client:flutter`, `dartisan mcp:serve`, `adopt` & `route:diff`, SQLite WAL replication, Redis/Valkey, S3, sessions/CSRF, Scout (full-text search), Pulse, Log Viewer, Permissions, Activity Log, Media Library, Excel, Payments, LiveKit, Google, Teorion, Teobiefy; latest **<!-- release -->1.38.0<!-- /release -->** | ✅ done |
| **1.28** | Released in `1.28.0`: typed columns, relations and requests (`Model.cols`, `Model.rels`, `createWith`, `FormRequest<T>` and `request:sync`, `Mw.*`, `Routes.*` and `names:sync`), SIMD vector rerank in Scout, `daravel_mcp` (`laravel/mcp` servers over Streamable HTTP & stdio), `daravel_horizon` (isolate queue supervisor & dashboard), `daravel_reverb` & `daravel_reverb_client` (standalone Pusher server & Dart/Flutter Echo client), `daravel_lints_plugin` (live IDE analyzer plugin) | ✅ done |
| **1.29** | Released in `1.29.0`: load shedding on by default in production and `HTTP_MAX_CONCURRENCY`, graceful shutdown that waits for the requests in flight, the registered `api` middleware group on every API route and the `web` group on every web route unless a web route already runs one of its middleware, maintenance mode in a shared cache store, W3C Trace Context, direct uploads to S3 and temporary URLs in the media library, the MySQL and MariaDB client vendored into `daravel_mysql`, Zstandard in `daravel_teobiefy`, EdDSA through the system's `libcrypto` on Linux, and JSON written straight to UTF-8 bytes (`paginateJson`, `streamJson`) | ✅ done |
| **1.30** | Released in `1.30.0`: one HTTP isolate for each processor by default (at most 8; one with SQLite) and a cache they share, `SIGHUP` to swap a server of several processes to a new release, guests of an `auth` route sent to the login page, an error page with the source under `APP_DEBUG`, a limit in an eager load per parent, ES256 for JWTs, `TRUSTED_PROXIES`, schedules every few seconds, file uploads and streamed downloads in the HTTP client, `dartisan route:explain`, `schema:diff` and `doctor --live`, roles per team in `daravel_permission`, `.xls` workbooks and cell styles in `daravel_excel`, and Pulse data of every server in one database | ✅ done |
| **1.31** | Released in `1.31.0`: `idempotent()` routes that answer a repeated `Idempotency-Key` without running twice, `JwksVerifier` for tokens of Firebase, Google and other issuers, a lock around `migrate`, `HTTP_CANCEL_ON_TIMEOUT=enforce`, `Http.breaker`, `dartisan check` and `api:breaking`, `ServiceProvider.shutdown()`, warnings near the memory limit, `Storm` and `TestRedis` in `daravel_test`, updates and deletes that respect limit, offset and joins, new policies that refuse until a rule is written, and `daravel_native`, an experimental native HTTP engine | ✅ done |
| **1.32** | Released in `1.32.0`: `withSession(authenticateSessions: true)` and `guard.logoutOtherDevices(password)`, payments recorded before the gateway is asked and `dartisan payment:check --starting`, `DB.afterCommit`, `??` for the `jsonb` operators of PostgreSQL in raw SQL, `latestOfMany` relations that hold one row in every query, `validated()` that gives what the rules name, migrations that a second release does not run as well, a server of `APP_PROCESSES` that ends when none of its processes comes to listen, and less CPU for each query on MySQL and MariaDB | ✅ done |
| **1.33** | Released in `1.33.0`: less CPU for each request and for the database, a PostgreSQL client of Daravel's own (`DB_PGSQL_CLIENT`, `DB_REQUIRE_AUTH`), short reads that share a connection (`DB_PGSQL_SHARED_READS`, `DB_MYSQL_SHARED_READS`), `DB_SOCKET` for MySQL and MariaDB, singletons that take nothing of one request (`ScopeRequiredException`, found by `dartisan doctor`), `503` with `Retry-After` while the database is gone, `UnknownCommitException`, transactions across two connections, presence channels that survive the loss of a server, and an experimental native core of Daravel's own in `daravel_native` | ✅ done |
| **1.34** | Released in `1.34.0`: a `DB.transaction` that its own SQL has rolled back or ended is no success, a line at each stop that accounts for every connection, kept statements that are prepared again after a minute, one plan for a plain write on PostgreSQL, errors of PgBouncer told apart from the server's, a stop that waits for the answers still being written, and new connections taken in up to about twice as fast on `dart:io` | ✅ done |
| **1.35** | Released in `1.35.0`: paths, `Accept`, parameters that take several segments, resources, model events and validation rules as in Laravel, MySQL's `TINYINT(1)` and `BIT` read as numbers, `UUID` columns on MariaDB, connections to databases and Redis that the system watches, `db:transfer` by the whole primary key and to the last digit, presence channels that compare their members (`REVERB_SCALING_RECONCILE`), every frequency of Laravel's scheduler, images in mail (`embed`), Laravel's names of log channels, and MCP 2026-07-28 in `daravel_mcp` | ✅ done |
| **1.36** | Released in `1.36.0`: a swap to a new release for a server of one process (`SERVER_SWAP`), `bin/server serve:swap`, whose exit code tells a deploy script which release serves, an exit code for a stop that cut work off (`SHUTDOWN_REPORT_FORCED`), `Cast.encrypted` and `Cast.encryptedJson`, policies that answer 404 (`AuthResponse.denyAsNotFound`), `uniqueIds` for UUIDs and ULIDs beside the key, a model's query as a subquery, `useCurrentOnUpdate()`, `charset()` and `collation()` in migrations, `async` closures in a query refused, dates of the 1904 system in Excel imports, and the memory of large uploads given back to the system | ✅ done |
| **1.37** | Released in `1.37.0`: `dartisan profile`, which shows where the time of one route goes, `HTTP_SEND_TIMEOUT` for clients that stop reading their answer, a `schema:diff` that compares keys, indexes and foreign keys, middleware in the order of Laravel's `$middlewarePriority`, `migrate:rollback --step` that counts migrations, `truncate()` on PostgreSQL without `CASCADE`, jobs and scheduled tasks on Pulse's card of query storms, the metrics of embedded workers in `/metrics`, fewer instructions for a request on the native engine, and mends in queues, transactions, migrations, sessions, files, payments and the add-on packages | ✅ done |
| **1.38** | Released in `1.38.0`: 5 to 56 % less work for a request, a worker that keeps to `HTTP_MAX_QUEUE_DELAY` in a storm of requests and answers health checks within milliseconds, queue workers that wait while the database or Redis is away, `dartisan down` for workers and the scheduler too (`queue:work --force`, `evenInMaintenanceMode()`), stores, mailers and settings that cannot be right named at the start, a second server beside the first refused, `Schema.drop` on PostgreSQL without `CASCADE`, a `db:transfer` that reads its source as it was at one moment, version 0.2.0 of the native core, and mends in queues, validation, settings, backups, gzip, broadcasting and the add-on packages | ✅ done |
| **DX & Tooling** | Zero-boilerplate `part` codegen (`*.daravel.dart`) for ultra-clean model/request files, primary constructors in stubs, `fix_data.yaml` auto-migrations, and sub-second cached `dartisan` & MCP launcher | planned |
| **Runtime & Ecosystem** | Streaming outbound `Http` client v2 (streams, multipart & end-to-end `CancellationToken` for AI/LLM proxies), `daravel_otel` (OpenTelemetry `traceparent`), `daravel_socialite`, `daravel_telescope`, and pure micro-kernel driver split (a later `1.x` minor) | planned |

## Documentation

Guides live in [`docs/guide`](docs/guide/index.md), in English and in Indonesian
([`docs/guide/id`](docs/guide/id/index.md)): getting started, routing, validation, database,
responses, auth, background work, testing, deployment (Docker, Cloud Run, VPS), Laravel
coexistence, [migrating from Laravel](docs/guide/migrating-from-laravel.md), security, performance
and the generated [Laravel ⇄ Daravel parity table](docs/guide/parity.md).
`dart run tool/docs/generate.dart` builds the HTML site into `build/site`. Release notes are in
[CHANGELOG.md](CHANGELOG.md).

## Design process

The design is documented before it is built. Architecture, module specifications and the
slice-by-slice plan live in maintainer blueprints, with decisions recorded as binding ADRs. Code comments refer to them as `BLUEPRINT_V2 §…` and
`ADR-…`. The design decisions are kept in the maintainer's design records, which are not public.
What an application can observe of them (state scopes, the supervisor and its workers, the Laravel
coexistence defaults, the deliberate differences from Laravel) is in the [guide](docs/guide/index.md).

## Brand

<img src="docs/brand/svg/daravel-icon.svg" alt="Daravel icon" width="72" align="right">

The Daravel mark is an infinity loop: a blue loop for Dart and a red loop for the Laravel
heritage, for an application that runs on both side by side and migrates either way, framed in
gold ornament. Icons from 16 to 1024 px, a transparent mark, single-colour versions, light and
dark lockups, a social preview and `favicon.ico` live in [`docs/brand`](docs/brand), together
with usage rules. Every file is generated by `tool/brand/generate.dart`
(`dart run tool/brand/generate.dart`) from the illustration in `docs/brand/source`, which is the
source of truth.

## Quality gates

Every commit runs on Linux, Windows and macOS: `dart format --set-exit-if-changed`,
`dart analyze --fatal-infos` with strict casts, inference and raw types, `dart test` for every
package (including the Laravel conformance suite, the security suite and the `parity.yaml`
check), a docs freshness check, `dart build cli` of the starter and a smoke test against the
resulting bundle. Benchmarks run nightly (`bench/`).

```bash
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos
(cd packages/daravel && dart test)
(cd packages/daravel_lints && dart test)
(cd packages/daravel_test && dart test)
(cd packages/dartisan_cli && dart test)
(cd apps/daravel_starter && dart test)
(cd packages/daravel && dart test --tags conformance)   # Laravel contracts only
(cd packages/daravel && dart test --tags security)      # security suite only
dart run tool/docs/generate.dart --check
```

## Sponsoring Daravel

Support the continuous development of Daravel through GitHub Sponsors:

- [💖 Sponsor @daravel-dev](https://github.com/sponsors/daravel-dev)

## Contributing

Daravel is in its foundation phase and welcomes design discussion as much as code. Open an
issue to propose a design change, or a pull request that keeps every quality gate green.
Commits use DCO sign-off. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Security vulnerabilities

If you discover a security vulnerability, please report it privately as described in
[SECURITY.md](SECURITY.md) instead of opening a public issue.

## License & trademarks

Daravel is open-source software licensed under the [MIT license](LICENSE).
Code generated by `dartisan` (`new`, `make:*`, `model:sync`, `request:sync`, `names:sync`,
`client:flutter`) in your project
belongs entirely to you, with no additional license restrictions.
Text and closely followed logic from Laravel and Spatie, the MySQL wire
client `daravel_mysql` vendors from mysql_dart and zim32/mysql.dart, and
their MIT and BSD licenses, are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

**Trademark disclaimer:** "Laravel" is a trademark of Laravel Holdings Inc. "Dart" and "Flutter"
are trademarks of Google LLC. Daravel is an independent open-source project and is not
affiliated with, endorsed by, or sponsored by Laravel Holdings Inc. or Google LLC. Laravel is
referenced only to describe the design inspiration and interoperability (nominative fair use).
