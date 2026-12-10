# Upgrading to 1.28

This page is for an application that runs on Daravel 1.27.x and moves to
1.28. It lists the changes most likely to stop such an application or to
change what it does, the most severe first, with what to do about each. It
is not the complete list: that is the
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
`dartisan upgrade` moves the packages ([dartisan](dartisan.md#upgrading));
read items 1 and 2 before you run it, because they need action first.

## Checklist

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

## Also worth knowing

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
