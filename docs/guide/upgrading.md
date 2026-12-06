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

On MySQL and MariaDB, a CA in `DB_SSLROOTCERT` or `MYSQL_ATTR_SSL_CA` now
turns that check on, also with `DB_SSLMODE` unset or `require`: the
connection fails with a `HandshakeException` when the certificate does not
chain to that CA or does not name `DB_HOST`.

The table in [TLS to the database server](database.md#tls-to-the-database-server)
shows every mode.

### 4. One statement per `DB.statement`

On SQLite, MySQL and MariaDB, `DB.statement` and `DB.insertGetId` without
bindings ran every statement in their SQL; a second statement is now
refused and nothing runs. The call throws a `QueryException`: on SQLite its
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
now answers `403`, and so does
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
issuer add `exp`, or set `JWT_REQUIRED_CLAIMS` (the comma-separated claims
every token must carry, `exp` when unset) to empty to accept such tokens
again; the boot warns about that in production. An `exp`, `nbf` or `iat`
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

## Also worth knowing

- The boot also stops (`ConfigException`) for a `METRICS_TOKEN` that is set
  but empty, and for a `BCRYPT_ROUNDS` outside 4 to 31.
- Request headers have limits: `431` for one header above 16 KiB, more than
  32 KiB in all, or more than 100 headers (`HTTP_MAX_HEADER_LINE_BYTES`,
  `HTTP_MAX_HEADER_BYTES`, `HTTP_MAX_HEADERS`; `0` for none), see
  [Configuration](configuration.md#common-variables).
- [Validation](validation.md) decides more cases as Laravel does:
  `required_if:qty,5` applies for `'05'` and `5.0`, `confirmed` fails for
  `1234` against `'1234'`, `distinct` takes `1` and `1.0` as duplicates,
  `boolean:strict` accepts only `true` and `false`, and `email` accepts
  `user@localhost`.
- `sum()` over no rows is `0`, not `null`.
- `where(column, '!=', null)` is now `IS NOT NULL`; 1.27 compared the
  column with the text `!=`.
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

Everything else, the security fixes included, is in the
[changelog on GitHub](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
