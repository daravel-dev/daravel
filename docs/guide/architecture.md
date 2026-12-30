# Architecture

Daravel keeps Laravel's concepts and changes the mechanisms that an
ahead-of-time compiled, statically typed language cannot share with PHP.

## Request lifecycle

1. `bin/server` builds the application from `createApp()` in
   `bootstrap/app.dart` and boots it: environment, typed configuration and
   its validation, container bindings, service providers, routes.
2. Each request runs in its own scope (below), through the global
   middleware, the radix-tree router, the route's middleware, with route
   model binding after `auth` and `throttle`, declared validation (`.validates()`), and the handler.
3. The handler's result becomes a response: a `Response`, a resource, a
   model, a map or list (JSON), a string (text) or `null` (200, empty).
4. After the response is written, terminable middleware and
   `request.defer()` callbacks run.

`404`, `405` (with `Allow`), `HEAD` and `OPTIONS` behave as in Laravel, and
exceptions render Laravel's JSON error bodies.

## Service container

`Container` binds services as singletons, scoped (one per request, job or
command) or transient factories. Service providers have Laravel's two
phases:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-provider -->
```dart
final class BillingServiceProvider extends ServiceProvider {
  const BillingServiceProvider();

  @override
  void register(Container container) {
    container.singleton<PaymentGateway>((c) => StripeGateway(c.make<Env>()));
  }

  @override
  Future<void> boot(Container container) async {
    // Every provider has registered; resolving is safe here.
  }
}
```
<!-- /include -->

What `boot()` starts, `shutdown()` stops:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-provider-shutdown -->
```dart
final class ExchangeRateServiceProvider extends ServiceProvider {
  Timer? _refresh;

  @override
  void boot(Container container) {
    _refresh = Timer.periodic(
      const Duration(minutes: 5),
      (_) => unawaited(container.make<ExchangeRates>().refresh()),
    );
  }

  @override
  void shutdown(Container container) => _refresh?.cancel();
}
```
<!-- /include -->

`shutdown()` runs when the application shuts down, and also when a later
provider, or a later step of the boot, fails. Only the providers whose
`boot()` completed are called, the last one first, while the database, the
cache and the logger still work. A provider that throws half-way through its
own `boot()` releases what it started itself. What a provider keeps in a
field belongs to one application, so create it in `createApp()`, as above,
rather than sharing one.

What a binding opens when it is first resolved, and what is left to write at
the end, belong in a `withShutdown` hook, which also runs when the boot did not
complete:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-shutdown -->
```dart
// bootstrap/app.dart
.withShutdown((c) async => c.resolved<AuditTrail>()?.flush())
.withShutdown(
  (c) async => c.resolved<SearchClient>()?.close(),
  phase: ShutdownPhase.close,
)
```
<!-- /include -->

`c.resolved<T>()` gives a singleton that was made, under the type it was bound
as, and null for one that never was. An application stops in this order,
whatever the order of the calls in `bootstrap/app.dart`:

1. the timers and loops of `runDetached`, then the providers: nothing
   produces new work;
2. the hooks of `ShutdownPhase.flush` (the default), which write or send what
   is left while every client is open;
3. the framework's own clients (broadcasting, mail, HTTP), then the hooks of
   `ShutdownPhase.close`, which close a client;
4. the database connections, then the logger. A log handler may still write its
   last lines to the database when it closes: what it opens for that is closed
   after it, within `SHUTDOWN_TIMEOUT`. Not so once a boot has failed and its
   connections are closed: what is logged after that does not reach the
   database.

Work that still runs after that, such as a job past its timeout, gets a
`StateError` ("the application has shut down") when it asks for a database or a
Redis connection: nothing would close that one any more. For Redis this begins
in step 3, where `withRedis()` closes it, so a hook that writes to Redis
belongs in step 2, and a log handler that writes to Redis needs such a hook for
its last lines.

Within a phase, the hook added last runs first. That matters for two hooks of
the first phase that use each other: `withPulse()` before `withHorizon()`
lets Pulse record a slow query of Horizon's last write.

A provider or a hook that throws does not keep the others from running:
`Application.shutdown()` throws the first failure once all of them have run,
and logs the others. When the boot itself failed, or the server refused to
start, its error is the one you see. What was opened is then given ten seconds
to close, and each step left after them half a second more. A worker isolate
that is not ready within `SERVER_READY_TIMEOUT` is killed without any of this;
one whose boot fails gets twelve seconds.

`DeferredServiceProvider` registers its bindings the first time one of its
types is resolved.

For a few bindings, `withBindings` saves the provider class. Calling the
container (`c()`) resolves whatever type the argument needs, so factories
name no types, and `inject()` (Laravel's `resolve()`) does the same in
application code:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-bindings -->
```dart
// bootstrap/app.dart
.withBindings((c) {
  c.singleton((c) => StripeGateway(c())); // c() → Env
  c.singleton((c) => OrderService(c(), c())); // → StripeGateway, Logger
  c.scoped((c) => RequestAudit(c())); // → this request
})
```
<!-- /include -->

And in application code:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-inject -->
```dart
final class OrderController {
  OrderController({OrderService? orders}) : orders = orders ?? inject();
  final OrderService orders; // a fake in unit tests
}
```
<!-- /include -->

`withBindings` runs after the framework's own bindings, so it can replace
one, and before the providers register, so they can use its services.
`maybeInject<T>()` returns `null` when nothing is bound. The container is
not `get_it`: scoped services live in the request's zone, so concurrent
requests never see each other's instances.

The first request that needs a singleton builds it, and every later one gets
the same instance. So its factory cannot take anything that belongs to that
first request: a scoped service, `Request.current`, the user, the session, a
`Context` value or a locale the request chose. It gets a
`ScopeRequiredException` that names both. What the factory builds from a
`bind` counts as the singleton. There are two ways out: register the service
with `scoped` too, or let it keep the container and ask when it is used:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-singleton-scope -->
```dart
/// A singleton: it keeps the container, not this request's audit.
final class Invoices {
  Invoices(this._container);
  final Container _container;

  String paidBy() => _container.make<RequestAudit>().request.ip;
}

// .withBindings((c) => c.singleton(Invoices.new))
```
<!-- /include -->

`singleton(factory, keepsScoped: true)` allows it for one binding: every later
request then gets what the first one had. An `async` factory asks for its scoped
services before its first `await`: the scope of the first request may have ended
after it, and asking then throws a `StateError`.

What the factory starts and leaves running, such as an `async` body after its
first `await`, a timer or a stream it listens to, has no scope: a scoped service
is refused there too, `Request.current` is `null`, log lines have no request id,
and it is not cancelled with the first request. What would then be written for
the whole isolate, such as `Context.add` or `setCurrentLocale`, throws a
`StateError`. The work does stay in that request's transaction, if there was one,
and keeps what the request returned in memory for as long as it runs. A loop or a
stream for the life of the process therefore belongs in `runDetached`, which does
neither.

A singleton that is a `Future` is made once, also for requests that ask while it
is on its way. When it fails, each request that waits for it gets the error, and
the next one that asks makes it again. The factory has to make the future itself
or take it from the container. A future that was made before, at the start of the
application for example, tells a request nothing when it fails, and the request
waits on: start that work in a `SharedResult`, and return its `value`.

`dartisan doctor` finds these singletons before a request does. It makes every
one that is registered, in a request of its own, and fails for each that is
refused, with the file and line that asked, so `doctor --production` in front of
a deploy stops there. A factory that connects or starts something does so in
`doctor` too. The same check in a test of your application:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-singleton-check -->
```dart
test('no singleton takes what belongs to one request', () async {
  final failed = await app.buildSingletons();
  expect(failed.values.whereType<ScopeRequiredException>(), isEmpty);
});
```
<!-- /include -->

No middleware runs for that request, so it has no session, user, locale or
`Context` value: read the factories that ask for one only when it is there. A
singleton that cannot be made for another reason is a note in `doctor`, which
does not fail it: a key that is not set there, or a type that nothing registers.
Look at the second one: if a middleware puts that type into the request, as
`Session` is, a real request finds the singleton refused.

## Zones instead of global state

A PHP request starts from an empty process; a Dart server handles many
requests in one process at once. Daravel gives every request, queued job and
console command its own scope stored in a Dart `Zone`
(`Container.runScoped`). Facades such as `Auth`, `DB`, `Cache` and `Log`
resolve from the current zone first, so the authenticated user, the request
id in log lines or the active transaction belong to the request that is
running, even while others are suspended at an `await`.

Work that a request starts and does not await (a timer, a future, a stream it
listens to) keeps that request's scope, never the scope of the request that
happens to run at that moment. The scope ends with the answer and `terminate()`.
After that a scoped service, `Auth` and `Context` throw a `StateError`,
`Request.current` is `null`, the locale is the application's and log lines have
no request id. Read what such work needs before you start it and pass it on, or
dispatch a job, which carries the `Context`. For work that goes on for the life
of the process, use `runDetached`: it has no scope from the start. Do not call
`App.setLocale` there: outside a scope it sets the locale of the application.

Transactions use the same mechanism: `DB.transaction` puts its executor in
the zone, nested calls become savepoints, and queued jobs or
`dispatchAfterCommit` events wait for the outer commit.

## No reflection, explicit registries

AOT binaries have no `dart:mirrors`, and the compiler drops code that
nothing imports. What Laravel discovers by scanning folders is an explicit
list in `bootstrap/`: `migrations.dart`, `seeders.dart`, `jobs.dart`,
`policies.dart`, `listeners.dart` and `commands.dart`. `dartisan make:*`
maintains them, and `dartisan lint` reports a file left out of its registry
(not a policy or a listener: look after those two yourself).

## Imports

`package:daravel/daravel.dart` exports the whole framework. A file that
needs one area, or whose own names collide with the barrel's (an
application's `JwtException`, `UniqueRule`, `ModelNotFoundException` or
`CorsMiddleware`), imports a subset instead: `package:daravel/foundation.dart`
(application, container, configuration, facades, logging),
`package:daravel/http.dart` (requests, responses, middleware, routing),
`package:daravel/database.dart` (query builder, ORM, schema, seeding),
`package:daravel/auth.dart` and `package:daravel/validation.dart`. They export
the same declarations as the barrel, so a `hide` on the full import works
as well: `import 'package:daravel/daravel.dart' hide JwtException;`.

## Concurrency

With `APP_ISOLATES=N` (or `serve --isolates=N`), a supervisor starts N
worker isolates that share one port. It waits for every worker to be ready,
respawns a worker that crashes (and exits on a crash loop), and on `SIGTERM`
lets in-flight requests finish within `SHUTDOWN_TIMEOUT`.

Isolates share no memory, so state that must be process-wide is kept by a
coordinator in the supervisor's main isolate, and the workers send it
messages: rate limits (`throttle:60,1` means 60 per minute for the whole
server, not per worker), the `process` cache store, atomic locks and merged
metrics. Every store declares its scope (`isolate`, `process` or
`cluster`); a rate limit whose store is gone is counted
by the server itself, locks fail closed.

That state is one process's. `StateScope.process` fits one server or
container scaled up with `APP_ISOLATES=N`: every worker shares the rate
limits and the locks and values of the `process` cache store, without Redis
(the `process` store is the default `CACHE_STORE`; the `memory` store is
each worker's own).
Several containers or servers (Kubernetes, Cloud Run) each have a
coordinator of their own, so a limit of 60 becomes 60 per replica and a
lock holds in one of them only. There the state must be of the `cluster`
scope: point `CACHE_STORE`, `CACHE_LIMITER` and `QUEUE_UNIQUE_LOCK_STORE`
at `database`, or at `redis` with `daravel_redis`. Several processes on one
server (`APP_PROCESSES` above 1) are replicas too, and the server refuses
to start them until those three are shared
(see [Deployment](deployment.md#several-processes)).

## Time

Domain time (timestamps, token and cache expiry, schedules, signed URLs)
reads `Clock.now()`, so tests can freeze or move it with `freezeTime()` and
`travel()`.
