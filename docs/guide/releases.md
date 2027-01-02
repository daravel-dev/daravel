# Releases and versioning

Daravel `1.x` is the stable release line. Its packages (listed
at the top of the
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md))
are released together under one version,
published on [pub.dev](https://pub.dev/packages/daravel) by the verified
publisher `framework.daravel.dev`.

| Version | Highlights |
| :-- | :-- |
| `1.38.0` | Daravel 1.38.0. A request costs 5 to 56 % less work, a server goes on answering in a storm of requests, jobs outlast a database or Redis that is away for a moment, `dartisan down` holds workers and the scheduler too, settings that cannot be right are named at the start, and more than 120 mends, among them commands that deleted more than they should |
| `1.37.0` | Daravel 1.37.0. `dartisan profile` shows where the time of a route goes, clients that stop reading their answer are disconnected on Linux, `schema:diff` compares keys, indexes and foreign keys, middleware run in Laravel's order, `migrate:rollback --step` counts migrations, and more than 400 mends in queues, databases, migrations, sessions, files and the add-on packages |
| `1.36.2` | Daravel 1.36.2. A variable of an MCP resource template holds no separator however it is written, a batch of MCP requests leaves nothing behind, exists and unique compare a number with a column of texts as a text on MySQL and MariaDB, two sign-ins at once both stay signed in when the password gets a new hash, limits of one limiter with the same key count apart, and Stripe charges UGX and five currencies with thousandths right |
| `1.36.1` | Daravel 1.36.1. A rate limit counts the spellings of one key as one, and a user is found by those spellings and no others, an id that is a text is never read as a number, a password that is changed while somebody signs in stays, a JWT without a jti can be revoked, a role is refused to a model whose key its table cannot hold, and daravel_teobiefy encrypts JSON however its type is written |
| `1.36.0` | Daravel 1.36.0. A server of one process swaps to a new release without a refused request and tells the deploy script how it went, encrypted columns as in Laravel, policies that answer 404, model queries as subqueries, character sets and collations in migrations, and the memory of large uploads goes back to the system |
| `1.35.0` | Daravel 1.35.0. Paths, columns, rules and answers closer to Laravel's, a database or Redis that vanished is noticed after about a minute, db:transfer copies every value to its last digit, presence channels on several servers mend a list of members that went wrong, and MCP 2026-07-28 |
| `1.34.1` | Daravel 1.34.1. Long names, tiny chunks and keys that collide no longer make a request slow out of proportion to its size, decodeUntrustedJson for JSON that an application decodes itself, the rules distinct and in_array stay fast beside an exclude rule, a channel callback that answers with an empty Set or Iterable admits nobody, and the note on the roles that deleted users left says what its query finds and what it cannot find |
| `1.34.0` | Daravel 1.34.0. A DB.transaction whose SQL rolls it back is no success any more, each stop of the server says what became of every connection, plain writes on PostgreSQL keep their plan, and dart:io takes in new connections up to about twice as fast |
| `1.33.1` | Daravel 1.33.1. A server that stops under load answers or refuses all who had connected and keeps its deadline, no handler begins after the end of its server, and a nested transaction on PostgreSQL whose savepoint is gone fails again as in 1.32 |
| `1.33.0` | Daravel 1.33.0. Less CPU for each request and for the database, a PostgreSQL client of Daravel's own, singletons that refuse to keep what belongs to one request, a 503 with Retry-After while the database is gone, transactions that roll back when a query they did not wait for fails, UnknownCommitException, DB_REQUIRE_AUTH, DB_SOCKET for MySQL and MariaDB, short reads that share a connection, presence channels that tell who left when a server dies, an experimental native core of Daravel's own for DARAVEL_ENGINE=native, and many repairs |
| `1.32.1` | Excel imports whose rows cost what their own cells cost, with a limit for one row of a sheet or a CSV; several server-sent events at once reach a client whose writes end late, as on Windows; a stop during a long start ends with exit code 0; an answer of an S3 server is read in a time that grows with its length |
| `1.32.0` | Daravel 1.32.0. Sessions that end with a changed password and logoutOtherDevices, payments recorded before the gateway is asked, DB.afterCommit, the jsonb operators of PostgreSQL in raw SQL, latestOfMany relations that hold one row in every query, validated() that gives what the rules name, migrations that a second release does not run as well, a server of APP_PROCESSES that ends when none of its processes comes to listen, less CPU for each query on MySQL and MariaDB, and many repairs |
| `1.31.0` | Daravel 1.31.0. Updates and deletes that respect limit, offset and joins, policies of make:policy that refuse until a rule is written, safe retries with an Idempotency-Key, tokens of Firebase, Google and other issuers, a lock around migrate, HTTP_CANCEL_ON_TIMEOUT=enforce, a circuit breaker for the HTTP client, dartisan check and api:breaking, ServiceProvider.shutdown, memory warnings, outage tools for tests, 503 while Redis is down, an experimental native HTTP engine (daravel_native), and secrets masked in more forms of URL |
| `1.30.0` | Daravel 1.30.0. HTTP isolates sized to the processors by default (at most 8) with a cache they share, a swap of a running multi-process server to a new release, guests sent to the login page, a debug error page, eager-load limits per parent, ES256 tokens, route:explain, schema:diff and doctor --live, roles per team, reading .xls workbooks and cell styles in .xlsx exports, Pulse data of every server in one database, TRUSTED_PROXIES, and security fixes for revoked JWTs while Redis is down, EdDSA key errors, images that take long to convert, the Pusher debug log and MySQL logins without TLS |
| `1.30.0-rc.1` | Release candidate of 1.30.0. HTTP isolates sized to the processors by default (at most 8) with a cache they share, a swap of a running multi-process server to a new release, guests sent to the login page, a debug error page, eager-load limits per parent, ES256 tokens, route:explain, schema:diff and doctor --live, roles per team, reading .xls workbooks and cell styles in .xlsx exports, Pulse data of every server in one database, TRUSTED_PROXIES, and security fixes for EdDSA key errors, images that take long to convert, the Pusher debug log and MySQL logins without TLS |
| `1.29.3` | A session that ended while a request ran stays ended; a JWT request gets 503 while the store of the denylist cannot be read, and so does a request that needs the user of a session that cannot be read; a logout with the file store is on the disk before it is answered; a permission change reaches every server after a cleared cache too |
| `1.29.2` | TrustProxiesMiddleware with trustAll takes the client from the hop nearest the peer; IPv4-mapped peers match IPv4 ranges |
| `1.29.1` | A provider's timer that throws after boot no longer ends the worker; dartisan upgrade keeps an exact pin exact; guide notes on the embedded queue worker's queues and on mcp:serve on Windows |
| `1.29.0` | Daravel 1.29.0. Load shedding on by default in production, a stop that waits for the requests in flight and stops embedded workers within one SHUTDOWN_TIMEOUT, a handler limit per worker while the database pool is busy, the api and web middleware groups on the routes of their file, maintenance mode in a shared cache store, W3C Trace Context, direct S3 uploads in the media library, and EdDSA through libcrypto on Linux |
| `1.29.0-rc.4` | Fourth release candidate of 1.29.0. Web routes that run a middleware of the web group choose per route group again, embedded workers stop within one SHUTDOWN_TIMEOUT, a stop signal during start leaves nothing serving, dartisan upgrade sets every Daravel package and says what an upgrade needs checked |
| `1.29.0-rc.3` | Third release candidate of 1.29.0. Each worker sets its own handler limit while its handlers queue for a busy database pool (HTTP_MAX_CONCURRENCY is auto unless it is set), /metrics shows that limit and the requests in line, paginateJson returns a page of columns as JSON |
| `1.29.0-rc.2` | Second release candidate of 1.29.0. Graceful shutdown waits for the requests in flight, the header limits are applied with more than one isolate, HTTP_MAX_CONCURRENCY bounds the requests one worker handles at once |
| `1.29.0-rc.1` | Release candidate of 1.29.0. Load shedding on by default in production, the web and api middleware groups on every route of their file, maintenance mode in a shared cache store, W3C Trace Context, direct uploads to S3 and temporary URLs in the media library, the MySQL and MariaDB client vendored into daravel_mysql, Zstandard-compressed daravel_teobiefy responses, EdDSA tokens signed and verified by the system's libcrypto on Linux, and a security fix for HS256 JWT secrets of zero bytes |
| `1.28.2` | Security fix: the media library refuses a file whose name and content disagree as a page or XML, such as an image named .html |
| `1.28.1` | A partly failed start of several isolates stops the workers that did start; dartisan new writes a project that passes its own CI format step and keeps the CI's SQLite library; client:flutter validates file fields as files |
| `1.28.0` | Typed columns, relations, form requests and middleware tokens, every validation rule of Laravel 13, Dart 3.14 or later, the new packages daravel_horizon, daravel_reverb, daravel_reverb_client, daravel_mcp and daravel_lints_plugin, and security fixes for database TLS, multi-statement SQL, JWTs without exp, image conversions, rate limit keys and the MCP run_command allow list in production |
| `1.27.15` | A Redis lock whose SET a hanging server had not run yet when the command timeout came is no longer left taken; dartisan writes the imports of a registry as dart format lays them out and, in the imports region, in the order of directives_ordering |
| `1.27.14` | A client that disconnects mid-body, a number without an integer and bytes that are not UTF-8 are no longer server errors |
| `1.27.13` | Date casts write a date string in the column's format; a QueryException keeps a stack trace when the driver gives none |
| `1.27.12` | Fixes: each guard keeps the token it authenticated a request with and answers only from it, also on requests another guard authenticated; a guard given another user forgets the token of the user before; a warning for a guard registered under another name or under a name already taken |
| `1.27.11` | Fixes: withoutMiddleware leaves out the entries it names, an alias with parameters no longer takes every middleware of its class along; a warning, when the pool opens and in dartisan doctor, for a MySQL or MariaDB session that follows the server and is not at UTC |
| `1.27.10` | Fixes: a model's global scopes and soft delete constraint hold for queries whose conditions use OR, as Laravel's callScope groups them; trash flags apply to the whole query; chunkById and cursorPaginate group OR conditions before their bound |
| `1.27.9` | Fixes: the HTTP server keeps serving when a response cannot be written whole or an error reaches no request, and logs and counts both; only a request line that says exactly HEAD is a HEAD request |
| `1.27.8` | Fixes: BodyLimitsMiddleware only lowers HTTP_MAX_BODY and a route's bodyLimit decides; distinct:strict and distinct:ignore_case are read and compare as Laravel does; each scheduled task runs in its own scope; failed jobs are looked up by uuid without matching the id column; the queue-delay timer stops while the server is idle |
| `1.27.7` | Fixes: validated() keeps the input's shape, canonical list indexes and empty keys in the validator; distinct compares what its pattern matches; token abilities fail closed and a JWT is verified before it is revoked; a failed database open reaches every waiting request; logs redact every map and iterable, readiness errors kept out of the body; query and form input variables bounded |
| `1.27.6` | Fixes: xlsx cell references bounded to XFD and written at their column; Midtrans notifications confirmed through the status API, amounts and currencies compared, identifiers bounded; refused WebSocket upgrades answered through the ordinary response lifecycle; form method overrides read a body only where a matching route exists |
| `1.27.5` | Security fixes: WebSocket messages limited as a whole and control frames rate limited per connection; Encrypter checks payload field types; RedisEventStream reads Last-Event-ID safely; mass assignment matches guarded columns as Laravel does |
| `1.27.4` | Security fixes: markdown mail and mail addresses read in one pass; numeric validation rules in linear time |
| `1.27.3` | Security fixes: the request URL from the request line, a valid Host and the listener; forwarded headers only from trusted proxies; slashes and the bearer token read in one pass; a host at most 253 characters |
| `1.27.2` | Security fixes: broadcast channel names and linear-time channel patterns, distinct in linear time; sum and avg on PostgreSQL and MySQL; sequential publishing |
| `1.27.1` | Security fixes: linear-time matching for multipart part headers, numeric validation rules and WebSocket origin patterns; shutdown after password hashing |
| `1.27.0` | Bounded buffers, series and queues for production load, Laravel-faithful queue attempts with cancellation, SQLite IMMEDIATE transactions and busy retries, Pusher connection limits, SqlIdentifier, typed ids and cross-OS builds |
| `1.26.0` | Static files with versioned URLs, redis and cache session drivers, CSP with nonces, browser-style TestClient, consistent html.dart helpers with htmx, fail-closed rate limits, transaction timeouts, typed coordinator messages and isolate payloads |
| `1.25.0` | JWTs shared with tymon/jwt-auth, a strangler proxy that forwards forms, uploads and the client's Host as sent, byte-level shadow parity, Sanctum and JWT interop checked on Laravel 8 to 13, inline-JS and SRI checks |
| `1.24.1` | Every public API documented, Laravel equivalents in the guide, example apps with setup guides |
| `1.24.0` | Scout on the database engine with semantic and hybrid search, Pulse drift threshold, WebSocket example |
| `1.23.1` | Fix: a cache value Laravel wrote to a shared table is a miss, not an error |
| `1.23.0` | JSON:API resources checked against Laravel 13, `Concurrency`, `Process`, vector columns on PostgreSQL and MariaDB, debounced jobs, automatic eager loading, shadow parity and `LegacyKey` for migrations |
| `1.22.0` | Forms and files, 22 validation rules, route model binding, subdomains, JSON columns, Pulse N+1 detection |
| `1.21.1` | Exceptions pass through middleware, insert columns, integer cast, overlap lock |
| `1.21.0` | Session guard, bindings after auth, snake_case relations, PostgreSQL schemas and views, Cast.decimalString, accepted and declined rules |
| `1.20.1` | JSON sessions of Laravel 13 are kept, test:e2e --serve stays off the project database, adopt for Laravel 8 to 13 |
| `1.20.0` | New logo, single-pass PHP JSON, streamJson, doctor pool sizing for MySQL/MariaDB |
| `1.19.1` | Replication roll-over waits out a busy write lock |
| `1.19.0` | date_format, encrypted and partitioned sessions (database by default), PHP JSON options for teobiefy and phpCompatible |
| `1.18.1` | Laravel's pretty-printed error bodies, the validator stops after a failed required rule |
| `1.18.0` | Sessions, encrypted cookies and CSRF (daravel_session), COMPAT_LARAVEL_VERSION for Laravel 8 to 13, Crypt with PHP serialize(), APP_PROCESSES multi-process serving, a MySQL driver twice as fast |
| `1.17.0` | Pulse dashboard (daravel_pulse), `dartisan test:stress`, Playwright end-to-end suites (`e2e:install`, `test:e2e`) |
| `1.16.0` | Media library (daravel_medialibrary), `dartisan security:audit`, `coordinator:stats --url`, distroless Docker images, an example application, and full pub points for every package |
| `1.15.0` | Excel and CSV (daravel_excel), a log viewer (daravel_log_viewer), `dartisan pub:add` to install packages, and a fix for commands that never exited with `withPermissions()` |
| `1.14.0` | Activity log (daravel_activitylog) and S3 storage (daravel_s3), HTTP limits (body, idle, WebSocket frames), database timeouts, and broad hardening across queue, scheduler, storage and packages |
| `1.13.0` | LiveKit (daravel_livekit) and Google (daravel_google), load shedding (HTTP_MAX_IN_FLIGHT, HTTP_MAX_QUEUE_DELAY), doctor notes, an operations guide, worker-labelled metrics, presence events across servers fixed |
| `1.12.0` | Redis and Valkey (daravel_redis), roles and permissions (daravel_permission), query filters (daravel_teorion), cache tags, eager loading specific columns, typed unique violations and createOrFirst |
| `1.11.0` | Broadcasting across servers (REVERB_SCALING_ENABLED), cache and encrypted channels, 10k connections, one-statement rate limits, wakeable queue workers |
| `1.10.1` | Security fixes: JWT revocation on every isolate, queue:restart and queue:pause across processes, unique-job locks |
| `1.10.0` | Broadcasting with Laravel Echo (the Pusher protocol, as Reverb; `ShouldBroadcast`, `BROADCAST_CONNECTION`), bcrypt in C on Linux |
| `1.9.0` | Mail and notifications (queued, markdown theme, broadcast channel), `Broadcast` across isolates, `DB_URL`, `dartisan upgrade`, Indonesian guide, benchmark against Laravel |
| `1.8.1` | Fix: `client:flutter --state` adapters without paginators or uploads pass `dart analyze --fatal-infos` |
| `1.8.0` | Driver packages, `db:install`, `db:transfer`, `withDatabaseConnection`; `client:flutter --state`/`--watch`; per-connection transactions |
| `1.7.0` | `dartisan client:flutter`: typed Dart/Flutter client with the server's validation rules on the device |
| `1.6.0` | Server-sent events (`Response.sse`, Laravel `eventStream` frames) and WebSocket routes (`router.ws`) |
| `1.5.1` | Fix: JSON numbers outside the double range (`1e309`) are a 400 instead of a 500 or a stored Infinity |
| `1.5.0` | `daragic:export` (DAM), `TestTransport.socket`, `TouchableCacheStore.touch`; fix for shared rate limits under concurrency |
| `1.4.1` | Fix: security headers no longer pile up across requests on a running server |
| `1.4.0` | Live `/docs/api` reference, localization (`trans`, `transChoice`, 280 locales' plural rules), `cache.headers` and gzip, Pennant-compatible feature flags, `db:backup`; fix for `HEAD` responses |
| `1.3.0` | Model registry and `model:show`, `mcp:serve` `models`/`db_query`/`read_logs`/`last_error`, `mcp:install`, `SCHEDULE_TIMEZONE`, lint `invalid_timezone`, SQLite-free Docker images; fix for `timezone('UTC')` |
| `1.2.0` | DI bindings and `inject()`, fluent string/date/number helpers, Carbon calendar math, date query shortcuts, `DB.whenQueryingForLongerThan`, `Context`, typed HTML builder, IANA scheduler zones, `build --no-sqlite`, `mcp:serve` |
| `1.1.0` | Polymorphic relations, nested `whereHas`, relation aggregates, synchronous query input, chained rules, two new lints, near cache and shared rate limits; fixes for concurrent transactions, database cache counters and PostgreSQL subqueries |
| `1.0.0` | First stable release: file uploads, MySQL and MariaDB (`daravel_mysql`), `Http` client, maintenance mode, `db:show`/`db:table`/`tinker` |
| `1.0.0-beta.3` | Route metadata (`.validates()`, `.returns()`) and OpenAPI schemas, typed request input, `.env.encrypted`, `dartisan adopt`, embedded queue and scheduler, faster request path |
| `1.0.0-beta.2` | `dartisan` delegation, welcome page, Laravel queue guard, `PORT` fallback |
| `1.0.0-beta.1` | First public release: the complete Tier 1 framework |

The full notes are in the
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md)
and on the [GitHub releases](https://github.com/daravel-dev/daravel/releases)
page.

## Versioning

- Daravel stays on `1.x`; no `2.0` is planned. A patch release (`1.29.1`)
  only fixes bugs and never breaks existing code. A breaking change to the
  Dart API ships only in a minor release (`1.30.0`), never in a patch, and
  comes with a `Breaking:` note under "Upgrading can change what an
  application sees" in that release's changelog entry, a `dart fix`
  (`fix_data.yaml`) when the change is mechanical, and a deprecation for at
  least one minor release first when keeping the old API is cheap. An
  application that takes minor releases only after reading their notes can
  depend on `>=1.29.0 <1.30.0` instead of `^1.29.0`.
- The Laravel-facing formats (error and pagination JSON, Sanctum tokens,
  bcrypt hashes, `Crypt` payloads, shared tables) are locked by the
  conformance suite. They change only to match Laravel more closely, and the
  changelog says so.
- Security fixes are released for the `1.x` line; the `1.0.0` betas are no
  longer supported.
- A minor release can add names to `package:daravel/daravel.dart`. When an
  application declares a class with the same name, Dart reports it as
  imported from both wherever a file imports the two, so a new name that
  could clash is listed under "Upgrading can change what an application
  sees" in that release's changelog entry. Use the framework's class, or hide
  the name in the import:

  ```dart
  // 1.23.0 exports LegacyKey; this application keeps its own.
  import 'package:daravel/daravel.dart' hide LegacyKey;
  import 'package:my_app/app/support/legacy_key.dart';
  ```

## Branches

Like Laravel, Daravel keeps one branch per major version. `main` is where
development happens; `1.x` follows the latest `1.x` release. These docs exist
for both: `1.x` is the default, `main` describes unreleased work.
