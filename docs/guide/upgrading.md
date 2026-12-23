# Upgrading to 1.30

This page is for an application that runs on Daravel 1.29.x and moves to
1.30. It lists the changes most likely to stop such an application or to
change what it does, the most severe first, with what to do about each. It
is not the complete list: that is the
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
`dartisan upgrade` moves the packages ([dartisan](dartisan.md#upgrading)).
Read items 1 to 5 before you deploy: the first three change what a server
answers without a change to your code, and with some settings of the next
two a server no longer starts. 1.30 requires Dart 3.14 or later, as 1.29
does. An application still on 1.28 does [Upgrading to 1.29](#upgrading-to-129)
below first.

## Before you deploy

These changes of default behaviour reach a production server without a
change to your code. Check each before the first deploy; the numbers are
those of the checklist below.

- A server without `APP_ISOLATES` starts one HTTP isolate for each
  processor it may use, where it started one, and a cache without
  `CACHE_STORE` is shared by those isolates (item 1).
- A guest who asks for a page behind `auth` is sent to the route named
  `login`, unless the request says it expects JSON (item 2).
- `request.ip` behind a proxy can be another address, and
  `TRUSTED_PROXIES` in the environment is now read by the framework
  (item 3).
- `DB_POOL_SIZE=0`, a `DB_URL` with a wrong `sslmode` or `pool`, a
  `PULSE_STORAGE_DRIVER` other than `process` or `database` and some unique
  lock stores stop the boot (item 4).
- An application of `REVERB_APPS`, or a row of `reverb_apps`, with a limit
  that cannot work is refused (item 5).
- In a container held to fewer processors than its machine has, fewer
  isolates hash passwords (item 10).
- `SIGHUP` to a server of `APP_PROCESSES` above 1 swaps its processes
  instead of ending it (item 11).
- A server with several isolates opens one more connection to a database
  when it ends the sessions of a killed worker (item 12).
- The conversions of an uploaded image stop after two minutes (item 13).
- While Redis or the database that holds the cache is down, a request with
  a JWT gets `503` ([Also worth knowing](#also-worth-knowing)).

## Checklist

### 1. `APP_ISOLATES` and `CACHE_STORE` have new defaults

Affected: a server that does not set `APP_ISOLATES`, and every application
that does not set `CACHE_STORE`. `dartisan new` wrote both
`APP_ISOLATES=1` and `CACHE_STORE=memory` in `.env` until now, and a project
that still has them keeps what it has. To get the new defaults remove both:
with `CACHE_STORE=memory` left, `auto` stays at one isolate.

An unset or empty `APP_ISOLATES` is now `auto` for a server
(`dartisan serve`, `bin/server`, `Application.serveWith`): it starts one
HTTP isolate for each processor it may use, at most 8, where it started
one. It stays at one isolate with SQLite, with a cache, queue, session,
feature-flag or MCP store kept in the memory of one isolate, and with less
memory than two isolates need in a container. The line
`APP_ISOLATES=auto (the default): …`, which the server logs when it starts
and `dartisan doctor` shows, says the number and why. `serve --watch` runs
one isolate, and `serve --isolates=N` still wins.

An application on PostgreSQL, MySQL or MariaDB that now gets several
isolates should check:

- Memory: `auto` counts about 256 MiB for each isolate against the memory
  limit of a container. It reads the limits of cgroup v2 only: on a machine
  without a limit, on cgroup v1, or with a limit of the pod that the
  container cannot see, it goes by the processors. Set `APP_ISOLATES` (or
  `auto:2`, at most two) there when memory is short.
- Database connections: without `DB_POOL_SIZE`, the isolates share about 40
  connections, 5 to 10 each. A `DB_POOL_SIZE` you set, or a `pool` in
  `DB_URL`, is the pool of each isolate, and so is `HASH_CONCURRENCY` the
  hashing isolates of each.
- The server's own request limits count per isolate:
  `HTTP_MAX_IN_FLIGHT=40` admits 280 requests with seven isolates. Rate
  limits are still shared.
- State of your own (a static, a singleton, a timer that a provider starts)
  exists once in each isolate. Use the scheduler, an embedded worker or the
  cache for what must exist or run once.
- The start: the application boots once in the main isolate, then in every
  HTTP worker at the same time, so what a provider does at boot happens
  that many times. An HTTP worker that is not ready within 30 seconds ends
  the start: move slow work, such as filling a cache, out of the boot.
- A store of one isolate that only your code selects
  (`CacheConfig(defaultStore: 'memory')`) keeps the server at one isolate,
  but with the pool sized for several: set `APP_ISOLATES=1` there.
- What `main` registers outside `createApp`, such as the authorization
  callback of a dashboard, is not seen by the workers: register it inside
  `createApp`. The function given to `serveWith` must be one that can be
  sent to an isolate (top-level or static, holding no socket or open file).

An unset `CACHE_STORE` is now `process`, where it was `memory`: one store
for all isolates of the process, which holds the 10 000 entries used last
(`CACHE_PROCESS_MAX_ENTRIES`; `CACHE_MAX_ENTRIES` is for `memory` only). A
map or list as `jsonDecode` builds it (`Map<String, dynamic>`,
`List<dynamic>`) is read back as a new object, so changing it no longer
changes the cached value. Any other value, such as a `List<String>` or an
object of your own, is a copy only with several isolates: put a changed
value back instead of relying on either. A value that cannot be sent
between isolates (a `Response.download`, an open file, a stream, a closure
that holds one of them) is refused with an error once there are several:
cache the bytes, the path or the result.

A read is no longer free: such a map or list is decoded from JSON each time,
and with several isolates the read asks the main isolate, and throws a
`CoordinatorTimeoutException` when no answer comes within a second.
`CACHE_PROCESS_L1_TTL` (such as `1s`) saves the question for a value that is
read often: an isolate keeps what it read or stored for that long. It still
decodes a map or list each time, and hands out any other value as the same
object, so do not change that one. Keep a large map that every request
reads in the isolate yourself.

`Cache.flush()` on this store also ends the sessions that
`daravel_mcp` keeps in it.

To keep what 1.29 did, set `APP_ISOLATES=1` and `CACHE_STORE=memory`.
Upgrade `daravel_session` and `daravel_mcp` together with `daravel`, as
`dartisan upgrade` does ([Isolates](operations.md#isolates)).

### 2. A guest of an `auth` route is sent to the login page

Affected: an application with a route named `login`. A request without a
user to a route behind `auth` got `401` with a JSON body; it now gets `302`
to that route, as in Laravel, unless it expects JSON
(`Accept: application/json`, or an XHR). API clients that send the header
see no change. One that does not (a script, `curl`, a health check) gets
the redirect: send the header, or keep the `401` for the API:

```dart
.withMiddleware((m) => m.redirectGuestsTo(
      (Request r) => r.path.startsWith('/api') ? null : '/login',
    ))
```

`redirectGuestsTo((Request r) => null)` keeps the `401` for every request.

### 3. `request.ip` behind a proxy

Affected: an application behind a reverse proxy or load balancer. Rate
limits, logs and allow lists that go by `request.ip` follow it.

- The framework now reads `TRUSTED_PROXIES` (addresses and ranges, or `*`)
  and, when it is set, mounts `TrustProxiesMiddleware` itself, with the
  headers that `TRUSTED_HEADERS` names. An `.env` that already has a key of
  that name, for example one shared with a Laravel application, starts to
  work; a value that is not an address, a range or `*` stops the boot. An
  application that mounts its own `TrustProxiesMiddleware` in the global
  stack keeps that one.
- With `*` or `trustAll: true`, only the proxy that connects to the
  application is trusted, as in Laravel (since 1.29.2). Behind two proxies
  `request.ip` is then the address of the outer one: list the ranges of
  both in `TRUSTED_PROXIES` to get the client's.
- A hop of `X-Forwarded-For` with a port (`203.0.113.7:50001`) is now read
  without it, and one that is not an address (`unknown`) is never the
  client.

See [Behind a reverse proxy](operations.md#behind-a-reverse-proxy).

### 4. Settings that now stop the boot

Each of these used to be ignored, read as something else, or to fail later:

- A pool of the default connection, when that is PostgreSQL, MySQL or
  MariaDB, that is not a whole number of 1 or more: `DB_POOL_SIZE=0`, or
  `?pool=0` or `?pool=abc` in `DB_URL`. Another connection with such a pool
  fails when it is first used.
- In `DB_URL`, an `sslmode` that is not a mode, and an empty `sslmode`,
  `sslrootcert`, `sslcert`, `sslkey`, `server_public_key` or
  `public_key_retrieval`. On MySQL a misspelled `sslmode` was read as
  `require` (as `verify-full` when it began with `verify`) with only a
  warning, so without a CA the certificate was not checked.
- `PULSE_STORAGE_DRIVER` other than `process` or `database`. The key is
  Laravel Pulse's too: an `.env` shared with a Laravel application that has
  `database` there now turns the database storage of `daravel_pulse` on.
  Add `CreatePulseTables` to the migrations and run them, or set `process`.
  On SQLite `database` stops the boot too: set `process` there.
- With several isolates or the embedded queue worker, a
  `QUEUE_UNIQUE_LOCK_STORE` whose values are shared but whose locks are
  kept in each isolate (`CacheManager.extend(lockStore: ...)`): point its
  locks at `process`, the database or Redis.

A `DB_URL` for another driver than its connection's (a MySQL URL while
`DB_CONNECTION` is unset) does not stop the boot, but what the URL leaves
out, such as the port and the TLS settings, now comes from the settings of
that driver.

### 5. Reverb application settings are checked

Affected: a server of the Pusher protocol with several applications
(`REVERB_APPS`, or `REVERB_APPS_PROVIDER=database`). Refused are a
`max_message_size` or `activity_timeout` below 1, and under a
`rate_limiting` that is on a `max_attempts` or `decay_seconds` that is
below 1 or not a whole number, as well as an `enabled` that is not a
boolean (`"disabled"`). An entry of `REVERB_APPS` with one stops the boot.
A row of `reverb_apps` with one is refused while the server runs: its
clients are closed with `4100` and connect again once it is corrected, and
the `/reverb` dashboard lists it with the reason.

A limit written as text (`"max_attempts": "90"`) and an `enabled` of `1`,
`"true"`, `"yes"` or `"on"` now count as written, where the limit was 60 or
stayed off. The changelog has a query that finds the rows to look at.

### 6. MySQL and MariaDB: binary columns are bytes

Affected: code that reads a `BINARY(n)` or `VARBINARY(n)` column, or an
expression of the binary character set (`CAST(... AS BINARY)`, `UNHEX()`),
as a `String`. It is a `Uint8List` now, as `BLOB` already was: read as
text, a UUID in `BINARY(16)` had lost the bytes that are not valid UTF-8.
Use the bytes for a UUID or a hash, `utf8.decode(bytes)` for text kept in
such a column, or select text in SQL (`HEX(col)`, `BIN_TO_UUID(col)`).

### 7. SQLite: a `List<int>` is stored as JSON

Affected: code that writes bytes to SQLite as a plain `List<int>`. It is
now stored as JSON text (`[1,2,3]`), where it became a BLOB. Pass
`Uint8List.fromList(list)`, as MySQL and MariaDB already required.

On PostgreSQL a `Uint8List` is now sent as a `bytea` everywhere, where it
was sent as `\x...` text: for a `text` column, bind a `String`.

### 8. A limit in an eager load counts per parent

Affected: an eager load whose constraint has a `limit` or `offset`:

```dart
await Post.query().with_({'comments': (q) => q.latest().limit(5)}).get();
```

This loaded 5 comments in total and left the other posts without any; it
now loads up to 5 for each post, as Laravel does, so 100 posts can hold 500
comments. It needs window functions: on MySQL before 8.0.2, MariaDB before
10.2 or SQLite before 3.25 it throws an `UnsupportedError`. Such a
constraint, when it orders by a pivot or intermediate column, must now name
the table (`role_user.created_at`) ([A limit per
parent](orm.md#a-limit-per-parent)).

### 9. Models: increments fire events, and a changed key

These follow Laravel:

- `increment()` and `decrement()` on a model that exists fire `updating`
  and `updated`. An observer that returns `false` from `updating` cancels
  the write, and one that increments the model it observes from either
  event calls itself without end: run that increment in
  `model.withoutEvents(() => model.increment('hits'))`.
- The other columns given to `increment()` stay dirty after it, so a later
  `save()` writes them again, and `increment('hits', 1, {'id': newId})`
  throws.
- A model whose key was changed is saved, deleted and reloaded by the key
  it was read with. Code that changed the key of a loaded model to write to
  another row must load that row.
- After `delete()` on a model with soft deletes, its other unsaved changes
  stay dirty, and `restore()` writes them.

### 10. Fewer isolates in a container with a CPU limit

Affected: a server on Linux whose container may use fewer processors than
the machine has. Defaults that counted the processors of the machine now
go by the limit: with 2 of 48 processors, `HASH_CONCURRENCY` goes from 11
to 2 and `REVERB_SERVER_ISOLATES` from 48 to 2. A burst of logins then
waits longer, and past a small `HASH_QUEUE` a login gets `503`. A number
you set stays.

`reverb:start` runs at least two isolates by default, also on one
processor. With `QUEUE_CONNECTION=memory`, `QUEUE_UNIQUE_LOCK_STORE=memory`
or SQLite in memory it refuses to start with two: give it `--isolates=1`.

### 11. `APP_PROCESSES`: `SIGHUP` swaps, on a second bank of ports

Affected: a server with `APP_PROCESSES` above 1. `SIGHUP` starts the
release that is now at the path the server was started from and moves over
to it without refusing a request
([Swapping to a new release](deployment.md#swapping-to-a-new-release)). It
works from a server that already runs 1.30: `SIGHUP` still ends one of 1.29,
so the deploy that brings 1.30 itself needs a restart.

- A script that ended such a server with `SIGHUP`, without a terminal
  (systemd, a container), must send `SIGTERM`.
- Keep the ports `APP_PORT + N` to `APP_PORT + 2N - 1` free as well, and
  list them in the proxy. Until the first swap nothing listens on them.
- `/up/ready` must answer without authentication on the address the server
  binds, and a route of your own at that path must send the request's
  `x-daravel-process-token` header back: otherwise every swap is rolled
  back.

### 12. Sessions of killed workers

Affected: a server with several HTTP isolates on PostgreSQL, MySQL or
MariaDB. When its supervisor kills a worker, or one crashes, it now ends
the database sessions that worker left, whose row locks stayed until the
process exited. It opens one connection of its own for that: allow one more
in the limit of the database. On MySQL and MariaDB this needs
`performance_schema`, which MariaDB has off by default: without it the
session is left, with a warning in the log. Behind ProxySQL, MaxScale, or
PgBouncer in transaction or statement mode, set
`DB_TERMINATE_ORPHANED_SESSIONS=false`, because a session id there can
belong to another client.

The `application_name` of every PostgreSQL connection, also of a command or
a server with one isolate, now ends with a tag (`daravel #1f2e3d4c5b6a`): a
dashboard or query that compares the whole name should compare its
beginning.

### 13. `daravel_medialibrary`: conversions stop after two minutes

`MEDIA_CONVERSION_TIMEOUT` is 120 seconds when it is not set, where there
was no limit. Past it the conversions of a media fail with a
`TimeoutException`; the original is stored all the same. The time counts
from when the media has its turn, no longer the wait before it, which
`MEDIA_CONVERSION_MAX_QUEUE` bounds. `0` turns the limit off.

An image with a side longer than 65 535 pixels gets no conversions,
whatever `MEDIA_MAX_IMAGE_PIXELS` says. Nor does a progressive JPEG whose
scans together cover more than 16 times `MEDIA_MAX_IMAGE_PIXELS` pixels
([Limits](medialibrary.md#limits)).

### 14. Uploads and imports: old Office files have a type

A `.xls`, `.doc` or `.ppt` upload was `application/octet-stream`; it now
has its own type. `mimes:xls` takes such a file, as in Laravel, and
`mimetypes:application/octet-stream` no longer does.

`daravel_excel` reads `.xls` workbooks. Code that caught
`UnsupportedSpreadsheetFormatException` to ask for an `.xlsx` no longer
sees it for them, except for an Excel 5.0/95 or a password-protected
workbook; to go on refusing them, leave `xls` out of `mimes`.

### 15. Validation: a key that holds a dot

A dot in a key of the input is part of that key, no longer a level.
`in_array:a.b` reads the key `b` of `a` only. A parameter that meant a key
written `a.x` needs a `*` in place of its dot (`in_array:a*x`), as in
Laravel. Rules on `items.*.role` now also run on an item whose key is `a.b`,
where they were skipped, and report it as `items.a.b.role`.

### 16. Code that no longer compiles

- `ExcelType` has the new value `xls` and `JwtAlgorithm` the value `es256`,
  and `JwtKey` has the new subtype `Es256JwtKey`: a `switch` that names
  every case needs one more, or a default.
- `HttpException` has a method `render(Request)`, and `DaravelCommand` has
  `ask`, `secret`, `confirm` and `choice`: a subclass that declares a
  member of one of these names with another signature must rename it.
- A database driver of your own that implements `SessionTerminatingDriver`
  must take the named parameter `proceed` in `terminateSession`.

These compile but behave differently:

- The sets in `PermissionRegistrar.accessOf` can no longer be changed: copy
  them first (`{...access.roles}`).
- In `daravel_redis`, `subscribe()` on a closed client throws, and a
  connection from `RedisNodeClient.connect()` closes with its client.

### 17. New public names can clash with yours

1.30 adds public names to `package:daravel` and the other packages. Among
those of `package:daravel` are `Solution`, `SourceLocator`, `LiveDoctor`,
`RecentErrors`, `CacheEvent`, `CacheHit`, `CacheMissed`, `CacheStats`,
`PoolUsage`, `MetricSeries`, `RouteOutcome`, `RouteCandidate`,
`TransactionFailure`, `ServerSizing`, `Swapped`, `WorkerSessions`,
`StrictReadCacheStore`, `ReplacingCacheStore` and `redactUrl`; in
`package:daravel_session` `ReplacingSessionHandler`; in
`package:daravel_excel` `CellStyle`, `BorderStyle`, `HorizontalAlignment`, `VerticalAlignment` and `XlsReader`; and in
`package:daravel_test` `dartisan` and `CommandResult`. A file that uses one
of these names, and imports both the package and another library that
declares it, no longer compiles there (`ambiguous_import`): hide the
package's name in that file or rename yours. The changelog lists every new
name under "Upgrading can change what an application sees"
([Versioning](releases.md#versioning)).

## Also worth knowing

- While the cache store that holds the JWT denylist cannot be read, a
  request with a valid JWT gets `503 Service Unavailable` where its user is
  asked for, with every store. A cache store of your own that wraps a
  `redis`, `tiered` or `file` store must implement `StrictReadCacheStore`
  and pass `getStrict` and `manyStrict` on
  ([Authentication](auth.md#jwt)).
- `daravel_session` with `SESSION_DRIVER=database` inserts a session without
  looking first, and updates the row that has its id already: with one
  `INSERT ... ON CONFLICT` on PostgreSQL and SQLite, with an `INSERT` and
  then an `UPDATE` on MySQL and MariaDB. `sessions.id` must be the primary
  key or unique, as in Laravel's migration.
- `guard.logout()` changes `session.id`: what you keep under that id
  elsewhere must move with it.
- `Response.back(previous:)` follows only a path of this site, with its
  leading `/`, or a URL of its origin.
- A request with more than one `Host` line, equal ones too, gets `400`.
- On MySQL and MariaDB, a `DB.transaction` whose body catches a deadlock and
  goes on now fails with that error, or runs again with `attempts:`. It
  returned normally, although the server had undone what was written before
  the deadlock. Catch the error around `DB.transaction`, not inside it.
- `Schema.getColumns` on PostgreSQL gives the type of a time or timestamp
  column with its precision: `timestamp(0) without time zone`. Code that
  compares the type should compare its beginning.
- `Http.retryOnConnectionOr5xx` and `Http.retryOnConnectionOnly` no longer
  send a `POST` again after a connection failure that the server may have
  received. A failure before the connection opened is tried again as
  before.
- `CompressResponseMiddleware` compresses a body of 1 MiB or more on a
  worker isolate. `offloadAbove: null` keeps every body on the event loop.
- `daravel_permission`: `Role.delete()` and `Permission.delete()` keep the
  assignments when an observer cancels the delete.
- `migrate:fresh` drops tables it used to leave behind: on PostgreSQL those
  whose name begins with `pg`, such as `pg_orders`, and on SQLite those
  that begin with `sqlite` and one more letter, such as `sqlitedata`.
- `DaravelUri.withQuery` escapes `!`, `*`, `'`, `(` and `)` in the query, as
  PHP does: a test that compares such a URL needs the escapes.
- `dartisan horizon --dashboard` takes its request limits from the
  environment as `serve` does. A value that `serve` refuses now stops it.
- `dartisan lint` reports models in subfolders of `lib/app/models` that
  `bootstrap/models.dart` does not list.
- `dartisan mcp:install`, run again, registers a launcher that starts a
  compiled CLI: commit the `tool/dartisan_mcp.dart` it writes
  ([MCP](dartisan.md#ai-coding-agents-mcp)).
- ES256 is new for JWTs (`JWT_ALGO=ES256`). Signing the same claims twice
  gives two tokens, both valid: a test compares claims, not tokens.

## Upgrading to 1.29

This part is for an application that runs on Daravel 1.28.x, whether it
stops at 1.29 or goes on to 1.30. It lists the changes of 1.29 most likely
to stop such an application or to change what it does, the most severe
first, with what to do about each; the item numbers in it are its own.
Read its items 1 and 2 before you deploy, because a server that does not
meet them no longer starts. An application still on 1.27 does
[Upgrading to 1.28](#upgrading-to-128) below first.

### Before you deploy 1.29

These changes of default behaviour reach a production server, or its tests,
without a change to your code. Check each before the first deploy; the
numbers are those of the items below.

- `APP_KEY`: a production server without one no longer starts (item 1).
- An HS256 JWT guard whose secret is a placeholder of zero bytes no longer
  boots (item 2).
- Load shedding is on in production: a worker whose event loop is more than
  500 ms behind, or whose queries wait that long for a pooled database
  connection, answers `503` with `Retry-After: 1`. If you set a
  limit in `HTTP_MAX_QUEUE_DELAY`, as the `.env.example` of `dartisan new`
  did (`200ms`), your limit stays, and it now counts the wait for a
  connection too. `0` or `off` keeps it off; an empty value now means 500 ms
  (item 3).
- Each worker limits how many handlers it runs at once while they queue for
  the connections of a busy PostgreSQL or MySQL pool
  (`HTTP_MAX_CONCURRENCY`, new in 1.29, is `auto`). It then answers more
  requests a second, but one that runs no query waits in the same line, and
  the time in line is in neither `http_request_duration_seconds` nor
  `http_requests_in_flight`: look at alerts and autoscaling built on those.
  Set it to `0` to keep what 1.28 did
  ([Also worth knowing](#also-worth-knowing-for-129)).
- The `web` and `api` middleware groups, when the application has
  registered them, run on every route of `withRouting(web:)` and
  `withRouting(api:)`, unless the web routes name the `web` group or its
  middleware themselves (item 4).
- `dartisan doctor --production` exits 1 for an application with sessions
  and an `https` `APP_URL` whose `SESSION_SECURE_COOKIE` is not `true`
  (item 5).
- `whereLike(..., caseSensitive: true)` compares letter case on SQLite,
  MySQL and MariaDB, where it ignored it (item 12).
- A test whose `env` sets `DB_CONNECTION` and `DB_DATABASE` connects to
  that server, where it ran on SQLite in memory (item 15).
- A server told to stop waits for its requests, up to `SHUTDOWN_TIMEOUT`
  (30 s): give whatever stops it a longer grace period
  ([Also worth knowing](#also-worth-knowing-for-129)).
- `daravel_teobiefy` sends compressed zstd frames; `TEOBIEFY_ZSTD=stored`
  brings back those of 1.28 ([Also worth knowing](#also-worth-knowing-for-129)).

### 1. A production server needs an `APP_KEY`

Affected: a server that runs with `APP_ENV=production`, which is also the
default when `APP_ENV` is not set, and whose `APP_KEY` is empty or missing.
It no longer starts: it fails, before it binds its port, with a
`ConfigException` that names `APP_KEY`. So do `horizon --dashboard` and
`reverb:start` with `REVERB_SERVER_AUTH=local`. Set `APP_KEY` before
upgrading, with `dartisan key:generate` or in the environment of the
container. This includes smoke tests, health checks and CI jobs that start
a production build (`bin/server` with `APP_ENV=production` or with no
`APP_ENV`): give them a test key. Commands that do not serve are not
affected.

A key that is all zero bytes (`base64:AAAA...A=`, a placeholder) is not a
key either: with it an application now refuses every signed URL, its own
included, and logs a warning at boot. Replace it with a real key
(`dartisan key:generate --force`, because the placeholder counts as a key
that is set), and keep the old one in `APP_PREVIOUS_KEYS` while `Crypt`
must still decrypt what it encrypted. Signed URLs skip it there, and each
boot logs a warning for that entry until you remove it.

### 2. HS256 JWT secrets: no placeholder of zero bytes

Affected: an application with an HS256 JWT guard whose secret (`JWT_SECRET`,
or `APP_KEY` without it) is all zero bytes, or keeps fewer than 16 bytes
once its trailing zero bytes are removed. It no longer boots: registering
the guard throws a `ConfigException` that says so, and there is no setting
that turns the check off, because anybody could sign a token such a guard
accepted. Set a real secret: when the guard signs with `APP_KEY`, run
`dartisan key:generate --force`, which replaces the placeholder; when it
signs with `JWT_SECRET`, set a new one ([JWT](auth.md#jwt)). Tokens signed
with the old secret are refused. This includes test suites that boot with
the all-zero placeholder as `APP_KEY` and register a JWT guard: give them a
generated key (`dartisan key:generate --show` prints one without writing
it).

When you rotate an `APP_KEY` that a JWT guard signs with, list the old key
in the new `JWT_PREVIOUS_SECRETS` as well as in `APP_PREVIOUS_KEYS`:
`APP_PREVIOUS_KEYS` is not read for JWTs, so without it every JWT signed
before is refused, as in 1.28. See
[Rotating the HS256 secret](auth.md#rotating-the-hs256-secret).

### 3. Load shedding is on in production

Affected: a production server that did not set `HTTP_MAX_QUEUE_DELAY`. It
now answers `503` with `Retry-After: 1` while a worker's event loop is more
than 500 ms behind, or while its queries keep waiting more than 500 ms for
a pooled database connection, where it used to accept every request and
answer it later and later. A worker under that limit behaves as before. To
keep the old behaviour, set `HTTP_MAX_QUEUE_DELAY=0` (or `off`, or
`serve --max-queue-delay=0`); to pick another limit, set it.

An application that did set `HTTP_MAX_QUEUE_DELAY` now also sheds while its
queries keep waiting longer than that for a pooled connection. That
includes `200ms`, which `dartisan new` wrote into `.env.example` until this
release and which, in the bursts of a benchmark, refused requests where
the default refused none: set `500ms`, or remove the line to get the
default. `dartisan upgrade` names each `.env` file that sets less than
500 ms, and `dartisan doctor` notes it in production. `HTTP_MAX_QUEUE_DELAY=` (empty) in production now means the 500 ms
default; it meant no limit before. `/metrics` is never refused while
`METRICS_ENABLED` is on. See [Load shedding](deployment.md#load-shedding).

### 4. The `web` and `api` groups run on the routes of their file

`withRouting(web:)` now decides whether the web routes run the `web`
middleware group, when the application has registered one, as
`withSession()` of `daravel_session` does. When `webMiddleware:` is not
given, it decides once every route is registered:

- When no web route runs a middleware of the group itself, every web
  route is mounted in the group, as Laravel's `routes/web.php` runs it. A
  route runs one when it names `'web'`, a group of the application's that
  holds it, an alias of the group with the same parameters (`'session'`;
  `'throttle:60,1'` but not `'throttle:30,1'`), or the instance the group
  runs or one equal to it (the `const StartSessionMiddleware()` that
  `withSession()` registers, written again, is the same instance; a
  `StartSessionMiddleware(lottery: ...)` of its own is not), and does not
  leave it out with `withoutMiddleware`: the same rules by which a route
  runs each middleware once. A `web` group without middleware counts when
  a route names it, directly or through its groups. A route without
  methods, which never runs, does not count.
- When one does, the application already picks per route group what runs,
  as before 1.29: no web route is mounted in the group (one route that
  names it decides for all), each runs what it names, and boot logs a
  notice that names one such route. `webMiddleware: const []` keeps that
  without the notice.
- `webMiddleware:` decides instead: `const []` mounts none, and `['web']`
  mounts every web route in the group whatever they name, as 1.29.0-rc.1
  to rc.3 did.

Routes mounted in the group that did not name it now run it: they get a
session and its cookie, the `XSRF-TOKEN` cookie, cookie encryption
(cookies the route sets are encrypted, and a request cookie that does not
decrypt is dropped) and the CSRF check, so a `POST`, `PUT`, `PATCH` or
`DELETE` without the session's token answers `419`. A route called without
a session, such as a webhook under `web:`, keeps working with
`.withoutMiddleware(['csrf'])` on the route, with
`withSession(csrfExcept: ['webhooks/*'])`, or by moving it to `api:` or
`then:`. A WebSocket route (`router.ws`) mounted in the group runs it as
well; one for clients without a session belongs in `then:`, or leaves the
group out with `.withoutMiddleware(['web'])`.

A route that reads the session without saving it, such as a poll through a
read-only session middleware of the application, now runs the group's
session middleware too, which saves the session at the end of each
request, as Laravel's `StartSession` does. A poll that reads the session
before a logout and saves it afterwards can bring the old session back: if
the browser receives the poll's session cookie after the logout's, the
user can be signed in again. Leave the group's session out of such a `GET`
route with `.withoutMiddleware(['session', 'csrf'])` (its cookies stay
encrypted; with only `'session'` left out, `VerifyCsrfTokenMiddleware`
throws a `StateError`, even on `GET`), or mount it in `then:` with the
middleware it names.

With `webMiddleware: ['web']`, routes that also name the group or its
middleware run each of them once:

- A route's own `VerifyCsrfTokenMiddleware(except: [...])` no longer
  exempts it, because the group's check runs first: use one of the ways
  above.
- A route's own `StartSessionMiddleware` or `EncryptCookiesMiddleware`
  runs inside the group's and only calls the next layer: the session and
  the cookies work as before, but the inner one's own options (its GC
  `lottery`, its cookie `except`) do not apply. Cookies that must stay
  unencrypted go in `withSession(cookiesExcept: [...])`.
- The group is the outermost middleware of its routes, and a middleware
  runs where it first comes: one written before `'web'` in
  `router.group(routes, middleware: ['x', 'web'])` runs after the session
  is read and the CSRF check, as in Laravel, unless a middleware priority
  orders them otherwise. To keep it first, put it in
  `webMiddleware: ['x', 'web']` (here too, a priority comes first).

An application that registers an `api` group
(`middleware.group('api', [...])`) now runs it on every `withRouting(api:)`
route, also where the routes did not name it: a `throttle` or `auth` in the
group now answers for every api route, and `dartisan route:list`,
`dartisan openapi:generate` and `dartisan client:flutter` read the group on
each of them. A route that should not run the group leaves it out with
`.withoutMiddleware(['api'])` or moves to `then:`;
`withRouting(apiMiddleware: const [])` keeps every api route out of it. The
starter registers an empty `api` group, so its routes run what they ran
before.

On any route, a middleware named twice (in an outer group and again on
the route, or in two groups) ran twice and now runs once:
`'throttle:60,1'` named twice counts a request once against its limit.

In tests, a `POST` without the CSRF token to a web route mounted in the
group now gets `419`:
use `client.browser()` of `daravel_test` and `GET` a page first, or send
`_token` or `X-CSRF-TOKEN`
([Web routes](testing.md#web-routes-cookies-session-and-csrf)). `testEnv()`
and `bootTestApp` now set `SESSION_DRIVER=array`. With `withSession()` and
the database session driver, which is the default, a test of a web route
that boots without `testEnv()` or `bootTestApp` and without the `sessions`
table fails with `no such table: sessions`: set `SESSION_DRIVER=array` in
its environment, or migrate `CreateSessionsTable`.

### 5. `SESSION_SECURE_COOKIE` with an `https` `APP_URL`

Affected: an application with `withSession()` and an `https` `APP_URL`
whose `SESSION_SECURE_COOKIE` is not `true`; `dartisan install session`
writes `SESSION_SECURE_COOKIE=false`. It now gets a boot warning in
production, and `dartisan doctor --production`, which a deployment runs as
a gate, exits 1 on it. Set `SESSION_SECURE_COOKIE=true` before upgrading.

### 6. `Config.get('app')` holds the application keys

`Config.get('app.key')`, `Config.get('app.previous_keys')`,
`Config.get('app')` and `AppConfig.toMap()` now hold the application keys
as they are, where `app.key` used to be missing. Code that logs, returns or
serialises `Config.get('app')` or `AppConfig.toMap()` now writes the keys,
and the default `LOG_REDACT` matches neither `key` nor `previous_keys`:
leave the keys out there. Code that read `Config.get('app.key', fallback)`
always got the fallback and now gets the real key, so what it computed
with the fallback, an HMAC for example, comes out differently.

### 7. Signed URLs during a rolling deploy

The `signature` of a new signed URL differs from the one 1.28 computed for
the same URL. URLs signed by 1.28 keep verifying on 1.29, but a server
still on 1.28, during a rolling deploy or after a rollback, answers `403`
to URLs that 1.29 signed: set `SIGNED_URL_DECODED_KEY=true` until every
server runs 1.29, and remove it afterwards. A test that compares a signed
URL with a fixed string needs its new value.

A URL signed with a key that is now listed in `APP_PREVIOUS_KEYS` verifies
again, where it answered `403` before. To revoke every outstanding signed
URL by rotating `APP_KEY`, leave the old key out of `APP_PREVIOUS_KEYS`,
which also stops `Crypt` from decrypting with it. See
[Signed URLs](routing.md#signed-urls).

### 8. A request framed in two ways gets `400`

A client that sends `Transfer-Encoding: chunked` together with
`Content-Length`, or names `chunked` twice, now gets `400` and a closed
connection where its request was served before. A request framed in one
way is served as it was.

### 9. MySQL and MariaDB

`daravel_mysql` no longer depends on `mysql_dart`: its wire-protocol
client, mysql_dart 4.0.1, is vendored into the package, so it is maintained
and released with Daravel. Vendoring changes nothing in what the client
does. What an application can see of it:

- The `previous` of a `QueryException` is now `MySQLException`,
  `MySQLServerException`, `MySQLClientException` or
  `MySQLProtocolException` of `package:daravel_mysql`. A test such as
  `e.previous is MySQLServerException` with the class imported from
  `package:mysql_dart/exception.dart` no longer matches: import the class
  from `package:daravel_mysql/daravel_mysql.dart` instead. A file that
  imports both libraries and names one of the four classes gets an
  ambiguous-import error until it hides one.
- An application that imports `mysql_dart` directly must list it in its own
  `pubspec.yaml`: it no longer comes with `daravel_mysql`.
- A `MySqlDriver(onConnectionOpen:)` callback whose parameter is typed as
  mysql_dart's `MySQLConnection` no longer compiles: leave the type out.

Two more changes on these databases:

- A `DB_STATEMENT_CACHE_SIZE` that is set and is not a whole number of at
  least 1 now stops the boot (the default connection) or fails the
  connection; it was ignored before
  ([Prepared statements](database.md#prepared-statements-on-mysql-and-mariadb)).
- With the statement timeout in `server` mode, which is the default, and a
  `DB_QUERY_TIMEOUT` of 1.5 s or more (the default is 30 s), a wait for a
  row lock now fails half a second or more before the timeout, with error
  1205, which `transaction(attempts:)` retries
  ([Statement timeouts](database.md#statement-timeouts-on-mysql-and-mariadb)).

### 10. Dates read from text

Two changes. The first is for a server whose time zone (`TZ`, or the
system's zone when `TZ` is not set) is not UTC; the second applies in every
zone.

Text without a zone read by `parseDateTime` and the date casts no longer
depends on the zone of the machine: under a zone with daylight saving time,
a wall-clock time in the hour the clocks skip now reads as written, in UTC,
where it read an hour later, and `DatabaseNotification.createdAt` and
`readAt` read ISO-8601 text without a zone as UTC rather than in the
machine's zone. For a column that holds the wall clock of another zone,
1.29 has `Cast.dateTimeIn` and `Cast.dateIn`, see
[Sharing a database with a non-UTC Laravel app](database.md#sharing-a-database-with-a-non-utc-laravel-app).

`toJson` no longer calls an overridden `getAttr` for a `Cast.dateTime` or
`Cast.date` column whose value the driver gives as SQL date text (always on
MySQL and MariaDB, on SQLite when stored so), as Laravel's
`attributesToArray` does not call `getAttribute`. A model that changed such
a date in `getAttr` declares an accessor for it instead.

### 11. SQLite: a migration that rebuilds a referenced table

On SQLite, a table rebuild inside a transaction (every migration runs in
one by default) now fails with a `StateError` and changes nothing when
another table references the rebuilt one with `ON DELETE CASCADE`,
`SET NULL` or `SET DEFAULT` and has rows with a key; before, it deleted or
cleared those rows. Override `bool get withinTransaction => false` in such
a migration. A `refreshDatabase` test (`db.test`) runs inside a transaction
too: one that rebuilds such a parent table while its children have rows now
gets the `StateError`; delete the child rows first, or write that test with
`test` and `migrateFresh()`.

### 12. `whereLike` and letters outside ASCII

- On SQLite, the default, case-insensitive `whereLike(column, pattern)` now
  writes `column LIKE ?`, as Laravel's `SQLiteGrammar` does. Case is still
  ignored for `A` to `Z`, but `whereLike('name', 'Élan')` now finds `Élan`
  and no longer `élan`.
- On PostgreSQL it now writes `LOWER(column) LIKE LOWER(?)`, so the rows
  follow how the database folds letters; in a database with a libc locale
  whose `LC_CTYPE` is `C` or `POSIX`, a capital outside ASCII no longer
  matches its lower case.
- `whereLike(column, pattern, caseSensitive: true)` now compares letter
  case on SQLite, MySQL and MariaDB, where it ignored it: a query that
  relied on it matching `alice` for `Alice` returns fewer rows.

### 13. Uploads: a CSV is `text/csv`

A text upload that is CSV by libmagic's test (most comma-separated files of
three or more columns and lines) is now `text/csv` and `csv` for
`UploadedFile.mimeType`, where it was `text/plain` and `txt`: `mimes:txt`
without `csv`, and `mimetypes:text/plain` without `text/csv`, now refuse
it, and `hashName()`, `store()` and `extension` give `.csv` for it.
`mimes:csv,txt` takes it either way. 8-bit text (Windows-1252, ISO-8859-1)
and UTF-16 text with a byte order mark now read as `text/plain`, where they
were `application/octet-stream`
([File uploads](validation.md#file-uploads)).

### 14. `daravel_medialibrary`: conversions take turns

- With 64 turns already waiting in one isolate, an upload with conversions
  to make while it is added makes `toMediaCollection` throw
  `ConversionQueueFullException` before anything of it is stored; a request
  answers it `503`, and the client can send the upload again. In 1.28 all
  of them waited. `MEDIA_CONVERSION_MAX_QUEUE=none` brings that back.
- `MEDIA_MAX_CONCURRENT_CONVERSIONS` now counts media whose conversions run
  at once, each decoding its image once for all of them, where it counted
  conversions.
- While a file is added, `registerMediaConversions` is also called with the
  media not saved yet, its `id` null, to check the conversion queue before
  anything is stored: code there that reads the `id` must allow for that.
- A media file that is CSV by the test of item 13 is stored with the
  `mime_type` `text/csv`: `acceptsMimeTypes(['text/plain'])` now refuses
  it, so list `text/csv` too.
- A custom `Disk` now receives `putStream` for `addMedia`,
  `addMediaFromPath` and `addMediaFromDisk` from another disk, and `copy`
  for `addMediaFromDisk` on the media's own disk, where it received `put`
  with the whole file; the source disk of `addMediaFromDisk` receives
  `size` and `readStream` where it received `getBytes`.
- With `daravel_s3`, a media file now has the `Content-Type` read from its
  content, where it had the one of its extension. Objects stored before
  keep their type.

See [Conversions](medialibrary.md#conversions).

### 15. Tests choose their database by `DB_CONNECTION`

A test whose `env` (of `bootTestApp` or `testEnv`) sets `DB_CONNECTION` to
`mysql`, `mariadb` or `pgsql` together with `DB_DATABASE` now connects to
that server, where it ran on SQLite in memory: point it at a test database,
or add `'DB_URL': 'sqlite::memory:'` to stay on SQLite as in 1.28. Without
`DB_DATABASE` the database stays `:memory:`, and opening the connection
throws a `ConfigException` before any connection is made; so does a test
that uses the built-in connection named `pgsql`, `mysql` or `mariadb` by
name, which ran on SQLite in memory before. A test that sets `DB_DATABASE`
alone now uses that SQLite file. `testEnv()` now holds
`DB_DATABASE=:memory:` and an empty `DB_URL` instead of
`DB_URL=sqlite::memory:`, so a test that compares `testEnv()` with a map
sees the new values. Outside tests too, a PostgreSQL, MySQL or MariaDB
connection configured with the database `:memory:` now throws a
`ConfigException` when it opens.

### 16. New public names can clash with yours

1.29 adds public names to `package:daravel` and the other packages. Among
the top-level ones are `MaintenanceModeDriver`, `FileBasedMaintenanceMode`,
`CacheBasedMaintenanceMode`, `DiskWriteOptions`, `WriteOptionsDisk`,
`TemporaryUrlDisk`, `TemporaryUploadDisk`, `PresignedRequest`,
`PresignedPost`, `TraceContext`, `ColumnGeneration`,
`ColumnGenerationType`, `DatabaseBatchRepository` and
`AttemptReclaimableQueueDriver`, and in `package:daravel_medialibrary`
`InvalidUrl`, `MimeTypeNotAllowed`, `UnreachableUrl`,
`ConversionQueueFullException`, `PresignedMediaUpload` and
`InvalidUploadToken`. A file that imports a class of yours with one of
these names, and the package without a prefix, no longer compiles where it
uses the name (`ambiguous_import`): hide the package's name in that file or
rename yours. Also:

- `QueryBuilder` and `ModelQuery` have many new `or…` methods,
  `whereNested`, `whereNotLike` and `orWhereNotLike`, `QueryBuilder` also
  `paginateJson`, and `ModelQuery` also `whereNot`, `whereNotBetween`,
  `whereExists`, `whereNotExists`, `whereJsonContains`, `whereJsonLength`,
  `whereAll`, `whereNone` and `havingRaw`: an application extension on
  either type that declares a member of one of these names is now shadowed
  by the class's own method.
- A model with `InteractsWithMedia` that declares an instance member named
  `addMediaFromUrl`, `addMediaFromStream`, `addMediaFromBase64` or
  `addMediaFromPresignedUpload` with another signature no longer compiles.
- `Cast` is a sealed class with two new subtypes, `ZonedDateTimeCast` and
  `ZonedDateCast`: a `switch` that names every `Cast` subtype without a
  default case no longer compiles until it handles them.
- A class that `implements Migration` must now implement
  `withinTransaction` as well (`bool get withinTransaction => true` keeps
  the transaction).

The changelog lists each new name under "Upgrading can change what an
application sees" ([Versioning](releases.md#versioning)).

### Also worth knowing for 1.29

- `dartisan down` and `up` now boot the application, so an application that
  cannot boot can no longer be taken down or brought up with them: delete
  `storage/framework/down` by hand in that case. An `APP_MAINTENANCE_DRIVER`
  other than `file`, `cache` or empty, which was ignored, now stops the
  boot, and a `down` payload whose `except` entries have no leading slash,
  a trailing slash or a `*` now keeps more paths open than before
  ([Maintenance mode](deployment.md#maintenance-mode)).
- `daravel_permission`: an empty `PERMISSION_GUARD` (`PERMISSION_GUARD=`)
  made the guard an empty name; it is now `web`, as an unset one is. Roles
  and permissions created with that empty guard are no longer reached: move
  them with `UPDATE roles SET guard_name = 'web' WHERE guard_name = ''` and
  the same on `permissions`, then `dartisan permission:cache-reset`.
- A production server that keeps its cache, rate limits or unique-job locks
  in the `memory`, `array`, `process` or `file` store, the defaults
  included, logs one warning when it starts, unless `APP_CLUSTERED=false`
  is set. The server still starts.
- Reading a configuration key that no section defines logs a warning once
  per key in each isolate.
- A job cut short when Horizon stops now comes back at once rather than
  after `QUEUE_RETRY_AFTER`. With no tries left (`tries` is 1 by default)
  the next worker records it in `failed_jobs` with
  `MaxAttemptsExceededException` without running it.
- A scheduled command string with options
  (`schedule.command('queue:prune-batches --hours=48')`) now runs the named
  command with them; before, the whole string was taken as the command's
  name and the task failed each time it ran.
- The date rules read relative dates: `after:today`, `before:tomorrow` and
  `after:+1 week` now compare with the current date, where every value
  failed before, so a rule that relied on that failure passes values now. A
  field named `today`, `tomorrow` or like another relative date is no
  longer read by a date rule that names it.
- A request with a valid `traceparent` header has `trace_id`, `span_id` and
  `parent_span_id` in its log context, next to `request_id`: a log pipeline
  sees three more keys on those lines.
- `daravel_teobiefy` responses carry compressed zstd frames where they
  carried stored ones. Every zstd decoder reads both, so clients need no
  change; `TEOBIEFY_ZSTD=stored` brings back the frames of 1.28.
- A query whose nested group is empty used to fail with an SQL syntax error
  and now runs without that condition: a `daravel_scout` database search on
  a model whose `toSearchableArray()` names no column, and a
  `daravel_teorion` `Filter.multiLike([])`, now return every row the rest
  of the query allows.
- Under `COMPAT_LARAVEL_VERSION` 8 to 11, the body of `simplePaginate()` no
  longer has `current_page_url`, and under 8 the body of `cursorPaginate()`
  no longer has `next_cursor` and `prev_cursor`. The default, 12, writes
  the same keys as before.
- `daravel_excel`: an OLE2 compound file (a `.xls` workbook, a
  password-protected workbook) given to `Excel.import` or `Excel.toArray`
  now throws `UnsupportedSpreadsheetFormatException`, where it threw
  another error or, named `.csv`, was read as rows of noise.
- An htmx request for a dashboard page (Pulse, Horizon, Reverb, log viewer)
  gets `204` with `HX-Redirect` instead of the page.
- `dartisan test:stress` measures a redirect instead of following it, and
  `dartisan new` run from a source checkout without `--path-deps`, `--path`
  or `--source` exits with code 1 instead of creating a project.
- A server told to stop now waits for the requests in flight, up to
  `SHUTDOWN_TIMEOUT` (30 s by default); before, it ended 250 ms after the
  signal, whatever was being handled. Keep the grace period of whatever
  stops the server above that timeout, or lower the timeout: `docker stop`
  and Docker Compose wait 10 s, Kubernetes 30 s. Embedded workers
  (`serve --embed-queue`, `--embed-scheduler`, `--embed-worker`) stop in
  the same time, while the requests finish
  ([Graceful shutdown](operations.md#graceful-shutdown)).
- With more than one isolate, `HTTP_MAX_HEADER_BYTES`,
  `HTTP_MAX_HEADER_LINE_BYTES` and `HTTP_MAX_HEADERS` are now applied; the
  workers used the default limits, whatever these said. A server that set
  a stricter limit starts answering `431` to the requests over it.
- `HTTP_MAX_CONCURRENCY` (`serve --max-concurrency`) is new, and `auto`
  when it is not set: while the handlers of a worker queue for the
  connections of a busy PostgreSQL or MySQL pool, it runs about as many as
  the pool can serve and the other requests wait their turn in the order
  they arrived. In the Chirper reads with 400 connections a worker answered
  2 008 to 2 015 requests a second, and 1 305 without it. What it costs: a
  request that runs no query waits in that line too (206 ms in the middle
  of that load, 2.5 ms without), and exports of hundreds of queries get a
  larger share of the pool than the reads beside them. Metrics: the time in
  line is not in `http_request_duration_seconds` and the requests in line
  are not in `http_requests_in_flight`, so add `http_requests_waiting` to
  the dashboards, alerts and autoscaling that use them;
  `HTTP_REQUEST_TIMEOUT` starts after the wait. The handlers of a server
  that waits on other services, has no database or uses SQLite run as
  before. Set
  `0` or `off` to turn it off, or a number to fix the limit;
  `HTTP_MAX_QUEUE_DELAY` then counts the time in line as well
  ([Handler concurrency](deployment.md#handler-concurrency)).

## Upgrading to 1.28

This part is for an application that runs on Daravel 1.27.x, whether it
stops at 1.28 or goes on to a later release. It lists the changes of 1.28
most likely to stop such an application or to change what it does, the most
severe first, with what to do about each. Read items 1 and 2 of this part before
you run `dartisan upgrade`, because they need action first.

### 1. Dart 3.14 or later

Every package of 1.28 requires Dart SDK `^3.14.0`, which Flutter 3.50 or
later ships; 1.27 required `^3.13.0`. On an older SDK, `dart pub get` for a
`pubspec.yaml` that asks for 1.28 fails: version solving stops with a
message that names the SDK version the packages require. Upgrade the SDK
first, and with it every place that pins a version: `.fvmrc`, a
`dart:<version>` image tag in a `Dockerfile`, the `sdk:` of a CI job. The
`environment: sdk` of the application's own `pubspec.yaml` can stay as it
is.

### 2. MySQL and MariaDB: connections use UTC

Affected: an application on MySQL or MariaDB whose database server is in a
time zone other than UTC, and which does not set `DB_TIMEZONE` (the time
zone each connection asks the server for). In 1.27 a connection followed
the server's zone; in 1.28 it is `+00:00`. Nothing fails: the `TIMESTAMP`
values written before the upgrade (`created_at` and `updated_at` are such
columns in a table made with `timestamps()`) read back shifted by the
server's offset, and new ones hold the real instant. Before the application
starts on 1.28, either set `DB_TIMEZONE` to what
`SELECT @@session.time_zone` answers on a connection that sets no time zone
(often `SYSTEM`), which keeps everything as it was, or correct the stored
rows as [Session time zone](database.md#session-time-zone) describes. With
`DB_TIMEZONE` already set, or on a server at UTC, nothing changes.

### 3. Database TLS settings are checked

`DB_SSLMODE` sets TLS between the application and the database server, and
`DB_SSLROOTCERT` names the CA file that signed the server's certificate.

On PostgreSQL:

- A `DB_SSLMODE` other than `disable`, `allow`, `prefer`, `require`,
  `verify-ca` or `verify-full` (for example `required`) stops the boot with
  a `ConfigException`, `DB_SSLMODE "required" is not a PostgreSQL SSL mode`.
  1.27 connected without TLS. That is for the default connection; another
  connection fails the same way when it is first used.
- `require` together with `DB_SSLROOTCERT` stops the boot too: use
  `verify-full`, or `require` without `DB_SSLROOTCERT`.
- `verify-ca`, which 1.27 did not encrypt, is now encrypted and checks the
  certificate and the host name, as `verify-full` does.
- The mode is read in any case and with `_` for `-`: `REQUIRE` and
  `verify_full`, with which 1.27 connected without TLS, now encrypt, and
  `verify_full` checks the certificate.

On MySQL and MariaDB:

- `verify-full`, `verify-ca` and `VERIFY_IDENTITY` checked nothing in 1.27:
  as with every mode except `disable`, the connection was encrypted and the
  certificate was not looked at. They now check that the certificate chains
  to a root the system trusts or to the CA in `DB_SSLROOTCERT` or
  `MYSQL_ATTR_SSL_CA`, and that it names `DB_HOST`. The connection fails
  with a `HandshakeException` when the server uses the certificate MySQL or
  MariaDB generates on first start, a certificate from a CA that neither
  the system nor those settings name, or one that does not name `DB_HOST`.
  Give the CA, connect by the name in the certificate, or use `require`
  without a CA, which encrypts without checking as 1.27 did.
- A CA in `DB_SSLROOTCERT` or `MYSQL_ATTR_SSL_CA`, which 1.27 did not read,
  now turns the same check on with `require`, `REQUIRED` and `PREFERRED`
  too. With `DB_SSLMODE` unset it turns on TLS, which 1.27 left off, as
  well as the check.
- `DB_SSLMODE` set but empty, `DISABLED`, and `disable` written in another
  case (`DISABLE`) meant TLS without checks in 1.27, which encrypted for
  every value except `disable`. They now mean no TLS, except that an empty
  value with a CA turns on checked TLS, as an unset one does. Where TLS is
  now off, a server or an account that requires TLS refuses the
  connection, and any other accepts it unencrypted: set `require` to keep
  it encrypted.

The table in [TLS to the database server](database.md#tls-to-the-database-server)
shows every mode.

### 4. One statement per `DB.statement`

On SQLite, MySQL and MariaDB, `DB.statement` and `DB.insertGetId` without
bindings ran every statement in their SQL, and so did `DB.select` without
bindings on MySQL and MariaDB; a second statement is now refused and
nothing runs. The call throws a `QueryException`: on SQLite its
`previous` is a `MultipleStatementsException`
(`SQLite refused SQL holding several statements; run a script with DB.unprepared.`),
on MySQL and MariaDB it carries the server's syntax error (1064). This
mostly concerns a migration or seeder that runs a script in one call: run
it with `DB.unprepared(sql)`, which binds nothing, so keep input out of its
SQL. A trailing `;` is not a second statement. See
[One statement per call, and scripts](database.md#one-statement-per-call-and-scripts).

### 5. Dashboards are closed outside `APP_ENV=local`

Pulse (`daravel_pulse`) and the log viewer (`daravel_log_viewer`) answer
`403` in every environment except `local`, `testing` included, until a gate
(`viewPulse`, `viewLogViewer`) or a callback (`Pulse.auth`,
`LogViewer.auth`) allows the request.

Middleware alone no longer opens them: `withPulse(middleware: ['auth'])`
now answers `403` to a signed-in user (a request without one still gets the
`401` of `auth`), and so does
`withLogViewer(middleware: ['auth', 'can:view-logs'])` from the earlier log
viewer guide, whose gate has another name. Pulse behind
`['auth', 'can:viewPulse']` with that gate defined works as before.

Define the gate the package asks for, for example
`gate.define('viewLogViewer', (user, args) => user is User && user.isAdmin)`,
or set the callback inside `createApp` for an application without sessions.
A test that opens a dashboard sets the callback
(`Pulse.auth((request) => true)`) and clears it in `tearDown`
(`Pulse.auth(null)`). See "Who can see it" for
[Pulse](pulse.md#who-can-see-it) and the
[log viewer](log-viewer.md#who-can-see-it).

### 6. JWTs without `exp` are refused

The JWT guard now requires the `exp` claim (the expiry time): a signed
token without it, which 1.27 accepted and which never expired, is answered
with `401` like any invalid token. Tokens the guard issues
(`Auth.issueJwt`) have always carried `exp`, so this concerns tokens signed
elsewhere: by another service, or by your own code without `exp`. Have the
issuer add `exp`, or set `JWT_REQUIRED_CLAIMS` to empty to accept such
tokens again; the boot warns about that in production.
`JWT_REQUIRED_CLAIMS` lists the claims every token must carry, separated by
commas, and is `exp` when unset. An `exp`, `nbf` or `iat`
that is not a number is refused whatever the setting. See
[JWT](auth.md#jwt).

### 7. JSON and form bodies above 1 MiB

Affected: an application without `BodyLimitsMiddleware` in its global
middleware; a project made by `dartisan new` has it and already had these
limits. Without it, a JSON or `application/x-www-form-urlencoded` body
above 1 MiB, which 1.27 read up to `HTTP_MAX_BODY` (50 MiB), is refused
with `413` (`The POST data is too large.`). Raise the limit with
`HTTP_MAX_JSON_BODY` or `HTTP_MAX_FORM_BODY` (in bytes; `0` reads up to
`HTTP_MAX_BODY` as before), or for one route with `.bodyLimit(bytes)`;
[Configuration](configuration.md#common-variables) lists the variables. A
JSON body nested 512 levels or deeper is read as no input, so a `required`
rule answers `422`; `HTTP_JSON_MAX_DEPTH` sets that depth.

### 8. New public names can clash with yours

1.28 adds many public names to `package:daravel` and the other packages,
`Field`, `Patch`, `Channels`, `Ability` and `Mw` among them. A file that
imports a class of yours with one of these names, and the package without a
prefix, no longer compiles where it uses the name: `ambiguous_import`,
`The name 'Patch' is defined in the libraries ...`. Hide the package's name
in that file (`import 'package:daravel/daravel.dart' hide Patch;`) or
rename yours. A class declared in the file that uses it does not clash. The
changelog lists each new name under "Upgrading can change what an
application sees" ([Versioning](releases.md#versioning)).

### 9. Large images get no conversions

Affected: an application that converts images with `daravel_medialibrary`.
An image is no longer converted when its header declares more than
40 million pixels (`MEDIA_MAX_IMAGE_PIXELS`, counted as 8-bit RGBA, so a
16-bit RGBA PNG counts twice) or more than 1 000 frames
(`MEDIA_MAX_IMAGE_FRAMES`), when its metadata is past the limits
[Limits](medialibrary.md#limits) lists, or when it is not JPEG, PNG, GIF,
WebP, BMP or TIFF. The full-size photos of a 45 MP camera, or of a phone's
48 MP mode, are above the default. The original stays stored; a
`nonQueued()` conversion makes `toMediaCollection` throw
(`ImageTooLargeException` for a size or metadata past the limits, an
`ImageConversionException` otherwise), and a queued one fails its job. A
size below 1 in `width()`, `height()`, `fit()` or `crop()` fails the
conversion too. Raise `MEDIA_MAX_IMAGE_PIXELS` or `MEDIA_MAX_IMAGE_FRAMES`
if such images are expected; memory grows with them. An isolate runs at
most two conversions at once (`MEDIA_MAX_CONCURRENT_CONVERSIONS`), on the
framework's `Concurrency` workers, which they share with the application's
tasks. `daravel_medialibrary` needs `image` 4.13.1 or later.

### Also worth knowing for 1.28

- The boot also stops (`ConfigException`) for a `METRICS_TOKEN` that is set
  but empty, for a `BCRYPT_ROUNDS` outside 4 to 31, and for a guard
  registered under a name other than its own or under the name of a guard
  registered already.
- Request headers have limits: `431` for one header above 16 KiB, more than
  32 KiB in all, or more than 100 headers (`HTTP_MAX_HEADER_LINE_BYTES`,
  `HTTP_MAX_HEADER_BYTES`, `HTTP_MAX_HEADERS`; `0` for none), see
  [Configuration](configuration.md#common-variables).
- [Validation](validation.md) decides more cases as Laravel does:
  `required_if:qty,5` applies for `'05'` and `5.0`, `confirmed` fails for
  `1234` against `'1234'`, `distinct` takes `1` and `1.0` as duplicates,
  `boolean:strict` accepts only `true` and `false`, and `email` accepts
  `user@localhost`.
- `unique:` and `exists:` strings apply the `column,value` where conditions
  that follow their arguments, as Laravel does (`exists:users,id,active,1`);
  1.27 ignored them, so such a rule can now fail where it passed. A column
  without its value (`exists:users,id,active`) is an `ArgumentError` when a
  request or a test validates with it; `dartisan lint` reports these
  strings.
- `email:dns`, `email:filter` and the other modes of `email` were accepted
  and ignored in 1.27. They now apply, `email:dns` checking the domain,
  except `email:spoof`, which throws an `UnsupportedError` when the rules
  are built: a request that validates with it now fails.
- `queue:clear` needs `--force` when `APP_ENV=production`: without it the
  command now clears nothing and exits with 1.
- `sum()` over no rows is `0`, not `null`.
- `where(column, '!=', null)` is now `IS NOT NULL`; 1.27 compared the
  column with the text `!=`. `where(column, '>', null)`, and `null` with
  another comparison such as `<` or `>=`, now throws an `ArgumentError`.
- `makeVisible` on a model without a `visible:` list adds the named
  attributes to the output instead of showing only those, see
  [Serialization](orm.md#serialization).
- A broadcast made inside a database transaction waits for the commit and
  is dropped on rollback; `BROADCAST_AFTER_COMMIT=false` sends at once, as
  before, see [Broadcasting](broadcasting.md#origins-and-limits).
- MySQL and MariaDB: a statement stopped for running past
  `DB_QUERY_TIMEOUT` (30 s) fails with a `QueryException` whose `previous`
  is a `StatementTimeoutException`, and a write waiting for a row lock ends
  after that time too (error 1205), not after the server's 50 s, see
  [Statement timeouts](database.md#statement-timeouts-on-mysql-and-mariadb).
- Rate limit counters are stored under the SHA-1 of their key
  (`RateLimiter.storeKey`), so every limit starts over once at the upgrade,
  and the old entries of a cache table or of Redis expire with their
  window. During a rolling deploy in which old and new versions share a
  `CACHE_LIMITER=database` or `redis` store, each version counts under its
  own key, so a client can get up to twice the limit until every server runs
  1.28. Code that reads `limiter.store` with a key passes
  `RateLimiter.storeKey(key)`. A project made before 1.28.0 keeps its
  `login` limiter as it was; that of the starter and of the `api` template
  now lowercases the email
  (`(await request.string('email')).toLowerCase()`). See
  [Rate limiting](routing.md#rate-limiting).
- `HASH_CONCURRENCY` unset (or `0`) is no longer one hashing isolate per
  processor in each HTTP isolate, but what the isolates the Dart VM runs at
  a time leave for each, at most one per processor and at least 1: with the
  default VM flags and four `Concurrency` workers, 11 for one HTTP isolate,
  2 each for two, 1 each for three or more. Where that is fewer than
  before, a burst of logins is answered more slowly while the rest of the
  server keeps answering. `HASH_CONCURRENCY=<processors>` keeps the old
  number, and with it the warning of `serve` and the stalls it names; see
  [Isolates that run at the same time](deployment.md#isolates-that-run-at-the-same-time).

Everything else, the security fixes included, is in the
[changelog on GitHub](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
