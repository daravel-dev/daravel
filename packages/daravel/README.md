<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/svg/daravel-logo-horizontal-on-dark.svg">
    <img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/svg/daravel-logo-horizontal-on-light.svg" alt="Daravel Framework" height="84">
  </picture>
</p>

<p align="center">
  English · <a href="https://github.com/daravel-dev/daravel/blob/main/packages/daravel/README.id.md">Bahasa Indonesia</a>
</p>

<p align="center">
  <strong>Write like Laravel. Build with Dart. Accelerated by Rust.</strong><br>
  A batteries-included web framework for Dart: your app compiles to a native bundle you copy to the server.<br>
  <em>A Laravel-inspired, AOT-native backend framework for Dart with routing, validation, ORM, auth, queues, and wire compatibility.</em><br>
  The Rust part is an optional native HTTP core, <a href="https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#daravels-own-core">experimental and one setting away</a>.
</p>

<p align="center">
  <a href="https://daravel.dev"><img src="https://img.shields.io/badge/website-daravel.dev-FF2D20?logo=globe&logoColor=white" alt="Official Website"></a>
  <a href="https://pub.dev/packages/daravel"><img src="https://img.shields.io/pub/v/daravel.svg?label=pub.dev&color=0175C2&logo=dart&logoColor=white" alt="pub.dev version"></a>
  <a href="https://pub.dev/packages/daravel/score"><img src="https://img.shields.io/pub/points/daravel?color=16A34A&label=pub%20points" alt="pub points"></a>
  <a href="https://pub.dev/packages/daravel"><img src="https://img.shields.io/pub/popularity/daravel?color=blue" alt="popularity"></a>
  <a href="https://github.com/daravel-dev/daravel/actions/workflows/ci.yml"><img src="https://github.com/daravel-dev/daravel/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://dart.dev"><img src="https://img.shields.io/badge/Dart-%5E3.14-0175C2?logo=dart&logoColor=white" alt="Dart ^3.14"></a>
  <a href="https://dart.dev/tools/dart-build"><img src="https://img.shields.io/badge/AOT-native%20bundle-16A34A" alt="AOT native"></a>
  <a href="https://opensource.org/licenses/MIT"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
</p>

<p align="center">
  <a href="https://daravel.dev">Documentation</a> ·
  <a href="#why-daravel">Why Daravel</a> ·
  <a href="#laravel--daravel-at-a-glance">Laravel ↔ Daravel</a> ·
  <a href="#batteries-included-showcase">Features</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#the-daravel-ecosystem">Ecosystem</a>
</p>

---

## About Daravel

**Daravel** brings the developer experience of **Laravel** to Dart and Flutter developers. It combines expressive, elegant syntax and convention-over-configuration with the unrivaled superpowers of the Dart runtime: **AOT compilation to a self-contained native bundle**, static types from routes to database queries, and **multi-isolate concurrency** across all CPU cores on a single port.

Daravel is built to **coexist side-by-side with Laravel on the same database**: error payloads, paginator JSON, Sanctum personal access tokens, `$2y$` bcrypt hashes, `Crypt` payloads, and framework tables use Laravel 12's wire and storage formats, locked by a conformance suite.

> **Give your coding agent the Daravel docs.** The guide is an MCP server at
> `https://mcp.daravel.dev/mcp`: free, no account, read-only, in English and Indonesian, the latest guide, from the main branch. In Claude Code:
> `claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp`. Other clients
> take the URL as a remote (Streamable HTTP) server; [mcp.daravel.dev](https://mcp.daravel.dev)
> shows the rest. Inside a project, `dartisan mcp:serve` is the local counterpart that also
> knows the project itself.

---

## Why Daravel?

<p align="center"><img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/svg/daravel-runtime.svg" alt="Node graph of the Daravel runtime. Clients reach a reverse proxy over HTTPS; the proxy forwards HTTP to port 8000, which every worker isolate binds with shared: true, so the operating system hands each connection to one worker. Each worker runs the router, middleware and handler, gives every request a Zone scope for the Auth, DB, Cache and Log facades and DB.transaction, and opens its own database connections. In the main isolate, the supervisor spawns, respawns, drains and restarts the workers, and the coordinator keeps fixed-window rate limits, the values and locks of the process cache store, the JWT denylist, merged metrics, broadcast fan-out and presence members for every worker. Redis or the database is optional, for several servers or --processes." width="100%"></p>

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
   Move an application [endpoint by endpoint](https://daravel.dev/migrating-from-laravel.html).
6. **Routes that document themselves.**
   `router.postValidated('/posts', const StorePostRequest(), posts.store)` and `.returns(PostResource.schema)`
   make the kernel answer 403/422 before your handler runs, pass the handler its typed input, and
   feed `dartisan openapi:generate`, which turns the same Laravel rules (`required|email|max:255`,
   `items.*.id`, `confirmed`) into OpenAPI 3.1.
7. **Guard rails included.** Password hashing (bcrypt, Argon2id, PBKDF2) runs in compute isolates,
   so login spikes do not block the event loop. `dartisan lint` rejects SQL string interpolation,
   `dart:mirrors`, `print` and mutable statics in application code, and classes left out of a
   registry. A security regression suite and the conformance suite run in CI.

Measured, not claimed:
[`bench/`](https://github.com/daravel-dev/daravel/blob/main/bench/README.md) builds the servers
AOT and reports every scenario relative to a plain `dart:io` server in the same run. The numbers above are the
medians of three runs of the benchmark workflow (31 December 2026, 1.36.2) on 4-CPU GitHub Actions
Linux runners, where the load generator shares the machine. There Daravel's `GET /ping` reaches
105% of plain `dart:io` throughput with one isolate and 113% with four (the runs gave 82% to 105%
and 97% to 129%), and on the native engine 2.8 and 2.0 times it. The
[benchmarks page](https://github.com/daravel-dev/daravel/blob/main/docs/guide/benchmarks.md) sets
both engines beside Laravel, classic and on Octane, Laravel Go and Laravel Rust, with databases in
the path.

---

## Laravel ↔ Daravel at a Glance

Daravel keeps Laravel's names, semantics, and design patterns, adapting only the syntax to idiomatic modern Dart:

| Laravel 12 (PHP) | Daravel (Dart) |
| :--- | :--- |
| `Route::post('/posts', [PostController::class, 'store'])` | `router.postValidated('/posts', const StorePostRequest(), posts.store)` |
| `->middleware(['auth:sanctum', 'throttle:api'])` | `.middleware([Mw.auth(['sanctum']), Mw.throttle('api')])` |
| `public function rules(): array { return ['title' => 'required\|max:120']; }` | `Map<String, Object> rules(Request request) => {'title': Rules.required().max(120)};` |
| `$request->validate(['title' => 'required\|max:120'])` | `await request.validate({'title': Rules.required().max(120)})` |
| `$request->validated()['title']` | `data.title` (the typed input of `postValidated`) |
| `User::where('active', true)->paginate(15)` | `await User.where(User.cols.active.eq(true)).paginate(perPage: 15)` |
| `DB::transaction(fn () => $post->save())` | `await DB.transaction(() => post.save())` |
| `UserRegistered::dispatch($user)` | `await Event.dispatch(UserRegistered(user))` |
| `return new PostResource($post)` | `return PostResource(post)` |
| `Auth::user()` / `Auth::id()` | `await Auth.user<User>()` / `await Auth.id()` |
| `Cache::remember('stats', 3600, fn () => Stats::compute())` | `await Cache.remember('stats', 60.minutes, Stats.compute)` |

---

## Batteries-Included Showcase

Daravel's test suite compiles and runs the code below (`test/docs/package_readme_examples_test.dart`).

### 1. Expressive Routing with Automatic Validation & OpenAPI

<!-- include: packages/daravel/test/docs/package_readme_examples_test.dart#readme-routes -->
```dart
// routes/api.dart
router
    .postValidated(
      '/assessments',
      const StoreAssessmentRequest(),
      assessments.store,
    )
    .middleware([
      Mw.auth(['sanctum']),
      Mw.throttleLimit(maxAttempts: 60),
    ])
    .returns(AssessmentResource.schema, status: 201);
```
<!-- /include -->

### 2. Eloquent-Style ORM, Savepoints & Jobs After the Commit

`StoreAssessmentInput` is the typed input of `StoreAssessmentRequest`. `dartisan request:sync` writes it from the request's `Field` constants, one getter each (`data.title`, `data.score`, `data.email`).

<!-- include: packages/daravel/test/docs/package_readme_examples_test.dart#readme-store -->
```dart
// lib/app/http/controllers/assessment_controller.dart
Future<Object?> store(Request request, StoreAssessmentInput data) async {
  final assessment = await DB.transaction(() async {
    final assessment = await Assessment.createWith(
      title: data.title,
      score: data.score,
      email: data.email,
    );

    // A nested transaction is a savepoint.
    await DB.transaction(
      () => Audit.createWith(assessmentId: assessment.id, event: 'created'),
    );

    // Pushed after the outer commit, and not at all on a rollback.
    await Queue.dispatch(SendAssessmentReport(assessment.id));

    return assessment;
  });

  return AssessmentResource(assessment); // 201 Created
}
```
<!-- /include -->

### 3. Asynchronous Queues & Background Workers

<!-- include: packages/daravel/test/docs/package_readme_examples_test.dart#readme-job -->
```dart
// lib/app/jobs/send_assessment_report.dart
final class SendAssessmentReport extends Job {
  const SendAssessmentReport(this.assessmentId);

  final int assessmentId;

  @override
  String get jobName => 'send-assessment-report';

  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => [5.seconds, 30.seconds];

  @override
  Map<String, Object?> toJson() => {'assessment_id': assessmentId};

  @override
  Future<void> handle(JobContext ctx) async {
    final assessment = await Assessment.findOrFail(assessmentId);

    await Mail.to(assessment.email).send(AssessmentReportMail(assessment));
  }
}
```
<!-- /include -->

### 4. Real-Time Broadcasting over Server-Sent Events (SSE)

<!-- include: packages/daravel/test/docs/package_readme_examples_test.dart#readme-sse -->
```dart
// routes/web.dart
router.get('/live-scores', (request) async {
  final scores = await Broadcast.subscribe('scores');

  return Response.sse(scores.messages);
});
```
<!-- /include -->

---

## Quick Start

### Option A: The Dartisan CLI (Recommended)

Create a production-ready application with generators, migrations, and live-reloading:

```bash
# 1. Install Dartisan globally
dart pub global activate dartisan_cli

# 2. Scaffold a new Daravel project
dartisan new my_app
cd my_app

# 3. Run database migrations & seeders
dartisan migrate --seed

# 4. Start the dev server with Hot Reload
dartisan serve --watch
```

### Option B: Add to an Existing Package

```bash
dart pub add daravel
```

Create `bin/server.dart`:

<!-- include: packages/daravel/test/docs/package_readme_server.dart#readme-server -->
```dart
import 'dart:io';

import 'package:daravel/daravel.dart';

Application createApp() => Application.configure(basePath: '.')
    .withRouting(
      api: (router) {
        router.get('/ping', (_) => {'status': 'ok', 'framework': 'Daravel'});
        router.post('/echo', (request) async {
          final data = await request.validate({
            'message': Rules.required().string(),
          });
          return data.toMap();
        });
      },
    )
    .create();

Future<void> main() async {
  exitCode = await Application.serveWith(createApp);
}
```
<!-- /include -->

Run it:

```bash
dart run bin/server.dart
```

---

## The Daravel Ecosystem

The Daravel framework is designed around modular, high-cohesion packages:

| Package | pub.dev | Description |
| :--- | :--- | :--- |
| **[`daravel`](https://pub.dev/packages/daravel)** | [![pub](https://img.shields.io/pub/v/daravel.svg)](https://pub.dev/packages/daravel) | Core framework: Router, ORM, Auth, Queues, Mail, Cache, Supervisor |
| **[`dartisan_cli`](https://pub.dev/packages/dartisan_cli)** | [![pub](https://img.shields.io/pub/v/dartisan_cli.svg)](https://pub.dev/packages/dartisan_cli) | CLI developer tool: generators, dev server, migration engine, native builds |
| **[`daravel_test`](https://pub.dev/packages/daravel_test)** | [![pub](https://img.shields.io/pub/v/daravel_test.svg)](https://pub.dev/packages/daravel_test) | Testing toolkit: `TestClient`, database fakes, Laravel wire conformance |
| **[`daravel_lints`](https://pub.dev/packages/daravel_lints)** | [![pub](https://img.shields.io/pub/v/daravel_lints.svg)](https://pub.dev/packages/daravel_lints) | AST-based lint rules against reflection, SQL interpolation, and memory leaks |
| **[`daravel_mysql`](https://pub.dev/packages/daravel_mysql)** | [![pub](https://img.shields.io/pub/v/daravel_mysql.svg)](https://pub.dev/packages/daravel_mysql) | High-performance MySQL & MariaDB driver |
| **[`daravel_permission`](https://pub.dev/packages/daravel_permission)** | [![pub](https://img.shields.io/pub/v/daravel_permission.svg)](https://pub.dev/packages/daravel_permission) | Database roles & permissions on spatie/laravel-permission's tables |
| **[`daravel_teorion`](https://pub.dev/packages/daravel_teorion)** | [![pub](https://img.shields.io/pub/v/daravel_teorion.svg)](https://pub.dev/packages/daravel_teorion) | Request-driven query filters with whitelists (laravel-teorion) |
| **[`daravel_livekit`](https://pub.dev/packages/daravel_livekit)** | [![pub](https://img.shields.io/pub/v/daravel_livekit.svg)](https://pub.dev/packages/daravel_livekit) | LiveKit server SDK: access tokens, rooms and participants, verified webhooks |
| **[`daravel_redis`](https://pub.dev/packages/daravel_redis)** | [![pub](https://img.shields.io/pub/v/daravel_redis.svg)](https://pub.dev/packages/daravel_redis) | Redis & Valkey across servers: cache, locks, rate limits, queues, broadcasting |
| **[`daravel_postgres`](https://pub.dev/packages/daravel_postgres)** | [![pub](https://img.shields.io/pub/v/daravel_postgres.svg)](https://pub.dev/packages/daravel_postgres) | High-performance PostgreSQL driver with binary float8 support |
| **[`daravel_sqlite`](https://pub.dev/packages/daravel_sqlite)** | [![pub](https://img.shields.io/pub/v/daravel_sqlite.svg)](https://pub.dev/packages/daravel_sqlite) | Embedded SQLite driver bundled with native build hooks |

---

## Documentation & Community

Comprehensive documentation and interactive guides are available at the official website:
👉 **[https://daravel.dev](https://daravel.dev)**

- [Getting Started & Installation](https://daravel.dev/getting-started.html)
- [Routing & Middleware](https://daravel.dev/routing.html)
- [Validation & Form Requests](https://daravel.dev/validation.html)
- [Database & Eloquent ORM](https://daravel.dev/database.html)
- [Authentication & Sanctum Tokens](https://daravel.dev/auth.html)
- [Laravel ⇄ Daravel Parity Table](https://daravel.dev/parity.html)
- [Migrating from Laravel (Strangler Fig)](https://daravel.dev/migrating-from-laravel.html)

## License & Trademarks

- **License:** Open-source software licensed under the [MIT License](https://github.com/daravel-dev/daravel/blob/main/LICENSE).
- **Trademarks:** "Laravel" is a trademark of Laravel Holdings Inc. "Dart" and "Flutter" are trademarks of Google LLC. Daravel is an independent open-source project and is not affiliated with or endorsed by Laravel Holdings Inc. or Google LLC.
