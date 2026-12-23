# Daravel documentation

Daravel is a backend framework for Dart that follows Laravel's philosophy
and compiles to a native AOT bundle. If you know Laravel, you
already know where things are: routes, controllers, form requests, Eloquent
style models, migrations, queues, the scheduler and `artisan` (here
`dartisan`).

Laravel and Daravel are designed to run **side by side on the same
database**. Error and pagination JSON, Sanctum tokens, bcrypt hashes, `Crypt`
payloads and the framework tables use Laravel's formats, and a conformance
suite keeps them that way. See [Laravel coexistence](laravel-coexistence.md).

The official packages are `daravel`, `dartisan_cli`, `daravel_test`,
`daravel_lints`, `daravel_mysql`, `daravel_sqlite`, `daravel_postgres`,
`daravel_redis`, `daravel_session`, `daravel_permission`, `daravel_activitylog`,
`daravel_excel`, `daravel_log_viewer`, `daravel_pulse`, `daravel_payments`,
`daravel_medialibrary` and
`daravel_teorion`,
released together by the verified
publisher [`framework.daravel.dev`](https://pub.dev/publishers/framework.daravel.dev)
on pub.dev; only packages from that publisher belong to this project.
Daravel runs on Linux, macOS and Windows servers (pub.dev also lists Flutter,
since the packages are plain Dart).

## Why Daravel?

![Node graph of the Daravel runtime. Clients reach a reverse proxy over HTTPS; the proxy forwards HTTP to port 8000, which every worker isolate binds with shared: true, so the operating system hands each connection to one worker. Each worker runs the router, middleware and handler, gives every request a Zone scope for the Auth, DB, Cache and Log facades and DB.transaction, and opens its own database connections. In the main isolate, the supervisor spawns, respawns, drains and restarts the workers, and the coordinator keeps fixed-window rate limits, the values and locks of the process cache store, the JWT denylist, merged metrics, broadcast fan-out and presence members for every worker. Redis or the database is optional, for several servers or --processes.](../brand/svg/daravel-runtime.svg)

*Every worker binds port 8000 with `shared: true`, so the operating system,
not the supervisor, hands each connection to a worker. The supervisor and
the coordinator share the main isolate; with `--processes=P`, each of the P
processes has a coordinator of its own.*

1. **One native bundle**: AOT machine code with SQLite bundled; no runtime
   or source on the server ([Deployment](deployment.md)).
2. **No reflection, no `build_runner`**: generators write plain Dart into
   explicit registries.
3. **Every core on one port**: a supervisor with worker isolates and a
   coordinator for locks, cache and rate limits, without Redis.
4. **Request state stays in its request**: `Zone` scopes for requests, jobs
   and commands; zone-aware transactions.
5. **Runs next to Laravel** on the same database
   ([coexistence](laravel-coexistence.md),
   [migrating](migrating-from-laravel.md)).
6. **Routes that document themselves**: `.validates()` and `.returns()`
   enforce 403/422 and generate OpenAPI 3.1 ([Routing](routing.md)).
7. **Guard rails included**: hashing in compute isolates, AST lints, and
   [security](security.md) and conformance suites.

Performance numbers come from a reproducible harness, never from claims
([Performance](performance.md), [Benchmarks](benchmarks.md)).

## Guides

1. [Getting started](getting-started.md): install, create a project, serve, build.
2. [Configuration](configuration.md): the environment, `.env`, typed settings and encrypted files.
3. [Architecture](architecture.md): the request lifecycle, the container, registries, isolates and zones, where they differ from Laravel's.
4. [dartisan](dartisan.md): the CLI: its commands, generators, `dartisan check`, and the MCP server for coding agents.
5. [Routing](routing.md): routes, groups, middleware, resources, rate limits.
6. [Validation](validation.md): rules, form requests, the 422 format.
7. [Database](database.md): migrations, the query builder, models, pagination.
8. [ORM](orm.md): models, typed columns and relations, eager loading, casts, scopes, events.
9. [Query filters](query-filters.md): listings filtered, loaded, sorted and paged from the query string, laravel-teorion's format.
10. [SQLite replication](sqlite-replication.md): the database streamed to S3 as it changes, restored when a container starts, as Litestream does.
11. [Responses and resources](responses.md): JSON, API resources, errors.
12. [Authentication and authorization](auth.md): tokens, JWT, hashing, Crypt, gates.
13. [Sessions, cookies and CSRF](sessions.md): Laravel-compatible sessions in a file or the `sessions` table, encrypted cookies and the CSRF token.
14. [Roles and permissions](permissions.md): database roles on spatie/laravel-permission's tables, middleware and gates.
15. [Activity log](activitylog.md): who changed what in your models, and activities logged by hand, in spatie/laravel-activitylog's table.
16. [Log viewer](log-viewer.md): a page that reads the log files from their end, filters them and follows them live, with secrets masked.
17. [Pulse](pulse.md): a dashboard of what the application is doing (requests, slow requests and queries, exceptions, queues and jobs) across every worker isolate.
18. [Cache, events, queues, scheduling](background.md): cache and locks, events, queued jobs and batches, scheduled tasks.
19. [Horizon](horizon.md): queue workers under supervisors that scale with the load, and their dashboard.
20. [Mail and notifications](mail.md): SMTP, mailables, and mail and database notifications.
21. [Broadcasting](broadcasting.md): Laravel Echo, the Pusher protocol as Reverb, private and presence channels.
22. [Excel and CSV](excel.md): exports and imports with Laravel Excel's concerns, streamed with constant memory, validated imports with row numbers.
23. [PDF](pdf.md): three ways to make a PDF, and how to serve and store it.
24. [Media library](medialibrary.md): files and images attached to models on Spatie's media table, with image conversions in pure Dart.
25. [Payments](payments.md): Midtrans, Xendit and Stripe behind one API, with webhooks verified and applied exactly once.
26. [LiveKit](livekit.md): video classrooms and meetings over WebRTC: access tokens, rooms and participants, verified webhooks.
27. [Google](google.md): users' Google Calendar through OAuth with refresh, service accounts, events with guests and Google Meet links.
28. [Teobiefy](teobiefy.md): encrypted API payloads compatible with teobiefy's protocol v1 on Laravel (X25519 handshake, ChaCha20-Poly1305).
29. [Redis](redis.md): cache, locks, rate limits, queues and broadcasting across servers, when one server is not enough.
30. [S3](s3.md): the `Storage` facade on S3, R2, MinIO and other compatible services.
31. [Scout](scout.md): search on the model's own table, by words or by meaning.
32. [Strings, helpers and collections](helpers.md): `Str`, `retry`, `once`, `pluck`, ...
33. [Localization](localization.md): translations, plurals, and the locale of a request.
34. [Feature flags](feature-flags.md): Laravel Pennant: features resolved once per scope and stored.
35. [HTTP client](http-client.md): outgoing requests with `Http`, retries and `Http.fake()`.
36. [MCP servers](mcp.md): tools, resources and prompts your application offers to AI clients.
37. [Flutter client](flutter-client.md): a typed client generated from the routes, with on-device validation.
38. [Testing](testing.md): `TestClient`, database helpers, fakes, conformance.
39. [Deployment](deployment.md): native bundles, Docker, Cloud Run, VPS (systemd + Caddy).
40. [Laravel coexistence](laravel-coexistence.md): the compatibility contract.
41. [Migrating from Laravel](migrating-from-laravel.md): move endpoints one at a time behind a proxy.
42. [Upgrading](upgrading.md): what to change when moving to a new minor release.
43. [Releases](releases.md): the release line and what each version brought.
44. [Security](security.md): secure defaults and the security suite.
45. [Performance](performance.md): the benchmark harness.
46. [Operations](operations.md): isolates, database connections, load shedding, metrics and shutdown in production.
47. [Benchmarks](benchmarks.md): Daravel against Laravel Octane and classic, and how to reproduce it.
48. [Laravel ⇄ Daravel parity table](parity.md): each Laravel API and its Daravel form (generated).

Bahasa Indonesia: [Dokumentasi Daravel](id/index.md).

Code samples in these guides are copied from compiled, tested files
(`packages/daravel/test/docs/guide_examples_test.dart`) by
`dart run tool/docs/generate.dart`, so they cannot go stale.
