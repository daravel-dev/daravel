# Configuration

## Environment files

Configuration comes from the environment, read in this order (later wins):

1. `.env` in the project root;
2. `.env.{APP_ENV}` (for example `.env.testing`), when `APP_ENV` is set;
3. the process environment;
4. overrides passed in code (`withEnv({...})`, used by tests).

The syntax is Laravel's (phpdotenv 5): comments, `export`, single and
double quotes, escapes in double quotes, values in double quotes that span
several lines, and `${NAME}` references. A bare `$NAME` stays as written, so
a password such as `p$ss` reads the same in Laravel and Daravel.

Put a value with a `#` in quotes. Without them Laravel ends the value at any
`#` (`ab#cd` is `ab`), Daravel only at one with a blank in front of it, so
the two read different values. `dartisan doctor` names such keys, not their
values (since 1.35.0).

A name without a value (`APP_ENV=`, `CACHE_PATH=`) is the default where
nothing else can be meant: `APP_ENV` (`production`), directories, tables,
hosts, the paths of the dashboards, and the names of a disk, guard or queue.
`null` reads the same there. `CACHE_PREFIX=`, `REDIS_PREFIX=` and
`SESSION_SAME_SITE=` do mean none. In the process environment, quotes around a
whole value are dropped, as in Laravel: `docker run --env-file` passes those
of the file on.

`dartisan key:generate` writes a fresh `APP_KEY`. Without a `.env`,
`APP_ENV` defaults to `production`. Under `APP_ENV=production` the server
(`serve`, `bin/server`) does not start without an `APP_KEY`; commands that
boot without serving, such as `migrate`, `db:seed` or `doctor`, still run
and log a warning, and `key:generate` never boots the application.

An `APP_KEY` that is one byte repeated 32 times (`base64:AAAA...A=`) is a
placeholder, not a secret: nothing boots with it, whatever the environment,
except with `APP_ENV=testing`, where it logs a warning. In
`APP_PREVIOUS_KEYS` such a key logs a warning and still decrypts, so copy it
there first if stored data was encrypted with it; then
`dartisan key:generate --force` replaces it.

## Encrypted environment files

`dartisan env:encrypt` writes `.env.encrypted` in the format of
`php artisan env:encrypt`; set `DARAVEL_ENV_ENCRYPTION_KEY` (or
`LARAVEL_ENV_ENCRYPTION_KEY`) and the application decrypts it in memory at
boot. See [Deployment](deployment.md#secrets-encrypted-environment-files).

## Typed configuration

Each module reads its variables into a typed section (`AppConfig`,
`DatabaseConfig`, `CacheConfig`, `QueueConfig`, ...), validated at boot:
debug mode in production, a malformed `APP_KEY` or an unknown
`DB_CONNECTION` stop the application with a clear message.

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#config-read -->
```dart
final app = Config.section<AppConfig>(); // typed
final name = Config.get<String>('app.name'); // dot notation, like config()
final key = Config.get<String>('app.key'); // APP_KEY, as config('app.key')
```
<!-- /include -->

`app.key` and `app.previous_keys` are `APP_KEY` and `APP_PREVIOUS_KEYS`,
as in Laravel's `config/app.php`; typed, they are `AppConfig.appKey` and
`AppConfig.previousKeys` (`AppConfig.key` is the section's name, `app`, as
for every section). `AppConfig.toString()` shows neither key, but
`Config.get('app')` and `AppConfig.toMap()` hold both as they are, as
`config('app')` does: do not log, return or serialise them. Log redaction
(`LOG_REDACT`) goes by the name of a field, not its path, so it does not
catch `key` there. An unset `APP_KEY` reads as an empty string: code that
signs with it should refuse an empty key.

`Config.get` returns the fallback for a key no section defines, as
`config()` does. Since that hides a setting nothing reads (an
`app.demo_password` with no `DEMO_PASSWORD` behind it), the application
logs one warning per such key, dotted or not, the first time each isolate
reads it:
`Config: [app.demo_password] is defined by no configuration section`. A
key that a section defines, or that was given a value with
`ConfigRepository.set`, is never reported, even when its value is `null`,
and neither is `Config.has`. At most 256 missing keys are tracked; the
warning for the first undefined key after that says so, and no other
follows. Read an environment variable of your own with
`env('DEMO_PASSWORD')`, or give it a section as below.

Your own settings get a section too:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#config-section -->
```dart
final class BillingConfig implements ConfigSection {
  BillingConfig(this.currency, this.trialDays);

  factory BillingConfig.fromEnv(Env env) => BillingConfig(
    env.string('BILLING_CURRENCY', 'IDR'),
    env.integer('BILLING_TRIAL_DAYS', 14),
  );

  final String currency;
  final int trialDays;

  @override
  String get key => 'billing';

  @override
  Map<String, Object?> toMap() => {
    'currency': currency,
    'trial_days': trialDays,
  };
}
```
<!-- /include -->

Register it in `bootstrap/app.dart`, and read it with
`Config.section<BillingConfig>()`:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#config-register -->
```dart
.withConfig(BillingConfig.fromEnv)
```
<!-- /include -->

`Env` has typed readers: `string`, `integer`, `boolean`, `duration`
(`30s`, `5m`, `500ms`), `list`, `url` and `enumValue`. Configuration is
frozen after boot.

## Common variables

| Variable | Default | Purpose |
| :-- | :-- | :-- |
| `APP_ENV`, `APP_DEBUG` | `production`, `false` | Environment and debug output |
| `APP_KEY`, `APP_PREVIOUS_KEYS` | none | `APP_KEY` encrypts (`Crypt`, cookies) and signs (signed URLs, HS256 JWTs without `JWT_SECRET`); after a rotation, the keys of `APP_PREVIOUS_KEYS` (comma separated) still decrypt cookies and `Crypt` payloads and verify signed URLs and `daravel_medialibrary` upload tokens, and never encrypt or sign. JWTs read `JWT_PREVIOUS_SECRETS` instead |
| `APP_CIPHER` | `AES-256-CBC` | `Crypt` cipher (as Laravel) |
| `SIGNED_URL_DECODED_KEY` | `false` | `true` signs new URLs with the decoded key, as 1.28 and earlier did ([Routing](routing.md#signed-urls)) |
| `JWT_SECRET`, `JWT_PREVIOUS_SECRETS` | `APP_KEY`, none | The HS256 secret of JWT guards (at least 32 bytes, at least 16 of them left once trailing zero bytes are removed), and the secrets of before a rotation of it or of `APP_KEY` (comma separated), which verify and never sign ([Authentication](auth.md#rotating-the-hs256-secret)) |
| `APP_HOST`, `APP_PORT`, `PORT` | `127.0.0.1`, `8000` | Server address; `PORT` of a container platform counts when `APP_PORT` is not set, and the host is then `0.0.0.0` unless `APP_HOST` says otherwise |
| `APP_ISOLATES` | `auto` | HTTP worker isolates; `auto` (or `auto:MAX`), and unset, for one per usable processor, held to memory, the VM, SQLite and state kept in each isolate (`CACHE_STORE=memory`, `QUEUE_CONNECTION=memory`, `PENNANT_STORE=array`, `SESSION_DRIVER=array`); a number fixes it, `1` for one ([Operations](operations.md#isolates)) |
| `APP_PROCESSES` | `1` | Server processes on consecutive ports behind a proxy ([Deployment](deployment.md#several-processes)); needs shared stores or `APP_PROCESSES_ALLOW_UNSHARED_STATE` |
| `APP_MAINTENANCE_DRIVER`, `APP_MAINTENANCE_STORE` | `file`, `CACHE_STORE` | Where `dartisan down` keeps maintenance mode: `file` (`storage/framework/down`) or `cache`, the `APP_MAINTENANCE_STORE` cache store that several servers share ([Deployment](deployment.md#several-servers)); unset or empty, the store is `CACHE_STORE` (Laravel's skeleton falls back to `database`). Another driver, or an unknown store with `cache`, fails the boot |
| `APP_CLUSTERED` | unset | Several instances of the app serve together (replicas behind a load balancer). `true`: the server does not start while `CACHE_STORE`, `CACHE_LIMITER` or `QUEUE_UNIQUE_LOCK_STORE` names a store that the instances do not share: `memory`, `array`, `process`, `file`, or one of your own whose scope is not `StateScope.cluster` (`CACHE_LIMITER=process` is always the built-in store, and `CACHE_STORE=array` the `memory` store); unset: a production server with such a store logs one warning; `false`: no check (a Daravel addition; [Deployment](deployment.md#several-replicas)) |
| `APP_PROCESSES_ALLOW_UNSHARED_STATE` | `false` | `true` accepts state of their own in every process or instance, under `APP_PROCESSES` and `APP_CLUSTERED`, and silences the warning |
| `FILESYSTEM_SHARED_DISKS` | unset | Local disks whose directory every instance mounts (comma-separated names), left out of the warning about disks on one machine under `APP_CLUSTERED` (a Daravel addition; [Deployment](deployment.md#several-replicas)) |
| `SESSION_DRIVER`, `SESSION_LIFETIME`, `SESSION_COOKIE` | `database`, `120`, `<app>_session` | Where sessions are kept (`database` needs the `sessions` table), encrypted cookies and CSRF, with `daravel_session` ([Sessions](sessions.md)) |
| `COMPAT_LARAVEL_VERSION` | `12` | The Laravel major (8 to 13) whose error and validation bodies the app answers with ([Laravel coexistence](laravel-coexistence.md#older-laravel-versions)) |
| `DB_CONNECTION`, `DB_HOST`, `DB_PORT`, `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD` | `sqlite` | `sqlite`, `pgsql`, `mysql` or `mariadb` (a path in `DB_HOST` is a PostgreSQL Unix socket) |
| `DB_SOCKET` | | File of the Unix socket of a MySQL or MariaDB server on this machine, as in Laravel; wins over `DB_HOST` ([Database](database.md#a-database-on-the-same-machine)) |
| `DB_URL` | | One URL instead of the keys above, as in Laravel 12: `postgres://user:pass@host:5432/app?sslmode=require`. Its parts replace the matching `DB_*` values; those it leaves out stay ([Database](database.md#database-urls)) |
| `MAIL_MAILER` | `log` (`array` in tests) | `smtp`, `log`, `array` or a registered transport ([Mail](mail.md)) |
| `MAIL_SCHEME`, `MAIL_HOST`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD` | `smtp`, `127.0.0.1`, `2525` | SMTP server; `smtps` (or port 465) for TLS from the start |
| `MAIL_FROM_ADDRESS`, `MAIL_FROM_NAME` | `hello@example.com`, `APP_NAME` | The default sender |
| `BROADCAST_CONNECTION` | `daravel` | Where broadcast events go: `daravel` (this server), `reverb`, `pusher`, `log`, `null` ([Broadcasting](broadcasting.md)) |
| `REVERB_APP_ID`, `REVERB_APP_KEY`, `REVERB_APP_SECRET` | none | The Pusher app this server serves Echo with (or the Reverb it sends to) |
| `REVERB_HOST`, `REVERB_PORT`, `REVERB_SCHEME` | none, 443, `https` | The Reverb `BROADCAST_CONNECTION=reverb` sends to |
| `REVERB_SCALING_ENABLED`, `REVERB_SCALING_CONNECTION` | `false`, default connection | Several servers share broadcasting through the database ([Broadcasting](broadcasting.md#several-servers)) |
| `REVERB_SCALING_DRIVER` | `database` | What the servers share through: `database`, or `redis` with [daravel_redis](redis.md) |
| `REVERB_SCALING_POLL`, `REVERB_SERVER_ID` | `100ms`, host and process id | How often servers read each other's events without `NOTIFY` (PostgreSQL has it), and this server's name |
| `REVERB_SCALING_RECONCILE` | `30s` | How often each server compares the members of its presence channels with what it told its clients, and sends them what they missed; `0` for never ([Broadcasting](broadcasting.md#several-servers)) |
| `REVERB_ENCRYPTION_MASTER_KEY_BASE64` | none | 32 bytes in base64 that `private-encrypted-` channels are encrypted with (`PUSHER_ENCRYPTION_MASTER_KEY_BASE64` with `pusher`) |
| `DB_CHARSET`, `DB_COLLATION`, `DB_TIMEZONE` | `utf8mb4`, `utf8mb4_unicode_ci`, `+00:00` | MySQL and MariaDB, as Laravel reads them, but the connection always speaks `utf8mb4`, whatever `DB_CHARSET` says. The session time zone is UTC since 1.28.0; set it for another zone, such as `SYSTEM` for the zone of the server's host (see [Database](database.md#session-time-zone)) |
| `DB_STRICT`, `DB_SQL_MODES`, `DB_ISOLATION_LEVEL` | server's | MySQL and MariaDB session settings, as Laravel's `'strict'`, `'modes'` and `'isolation_level'` ([Database](database.md)) |
| `DB_INIT_COMMANDS` | none | Statements separated by `;` that every new MySQL or MariaDB connection runs after the session settings, as Laravel's `PDO::MYSQL_ATTR_INIT_COMMAND` (`init_commands` in the connection options or `DB_URL`) ([Database](database.md)) |
| `DB_POOL_SIZE`, `DB_SSLMODE` | `10`, no TLS | Connection pool per isolate (unset with `APP_ISOLATES` auto or unset, or `auto`: sized for the isolates, [Operations](operations.md#database-connections)); TLS: `disable`, `require` (encrypted, not checked), `verify-full` ([Database](database.md#tls-to-the-database-server)) |
| `DB_SSLROOTCERT` (MySQL also `MYSQL_ATTR_SSL_CA`) | | CA file that signed the database server certificate. Given without `DB_SSLMODE` it means `verify-full`; `DB_SSLMODE=disable` keeps the connection without TLS |
| `DB_MYSQL_SERVER_PUBLIC_KEY`, `DB_MYSQL_PUBLIC_KEY_RETRIEVAL` | none, unset | MySQL without TLS: a PEM file with the server's RSA public key for `caching_sha2_password`, as PDO's `MYSQL_ATTR_SERVER_PUBLIC_KEY`, and whether the key may be asked of the server instead (`false` never; unset: unless a key is pinned) ([Database](database.md#mysql-without-tls-the-servers-public-key)) |
| `DB_SEARCH_PATH` (or `DB_SCHEMA`) | server's | PostgreSQL schemas of every connection (`billing, hr, public`), Laravel's `'search_path'` |
| `DB_CONNECT_TIMEOUT`, `DB_QUERY_TIMEOUT` | `10`, `30` | Seconds a PostgreSQL or MySQL connection may take to open, and a statement to run (`0` for none; a stuck statement would otherwise hold its pooled connection for ever) |
| `DB_MIGRATION_LOCK_TIMEOUT` | `60` | Seconds `migrate` and the other migration commands wait while another process migrates the same database (`0` to fail at once, `off` for no lock) ([Database](database.md#migrations)) |
| `DB_STATEMENT_CACHE_SIZE` | `32`, PostgreSQL `100` | Prepared statements each pooled connection keeps. On MySQL and MariaDB every connection of every process shares the server's `max_prepared_stmt_count` (16,382 by default) ([Database](database.md#prepared-statements-on-mysql-and-mariadb)); on PostgreSQL `0` keeps none ([Database](database.md#the-postgresql-client)) |
| `DB_PGSQL_SHARED_READS` | `0`, with `DARAVEL_ENGINE=native` `8` | PostgreSQL: how many short reads may use one connection at once when all are taken. `0` for none ([Database](database.md#short-reads-that-share-a-connection)) |
| `DB_MYSQL_SHARED_READS` | `0`, with `DARAVEL_ENGINE=native` `8` | MySQL and MariaDB: how many short reads that wait for a connection may go out in one write. Not behind ProxySQL, MaxScale or on Aurora ([Database](database.md#short-reads-in-one-write-on-mysql-and-mariadb)) |
| `DB_PGSQL_CLIENT` | `daravel` | The code that sends the queries to PostgreSQL: Daravel's own, or `package` for `package:postgres` ([Database](database.md#the-postgresql-client)) |
| `DB_REQUIRE_AUTH` | any, clear text only over TLS or on this machine | PostgreSQL: the logins the server may ask for (`scram-sha-256`, `md5`, `password`, `none`), separated by commas ([Database](database.md#how-postgresql-may-ask-for-the-password)) |
| `DB_IDLE_TRANSACTION_TIMEOUT` | none | Seconds a PostgreSQL or MariaDB session may stay idle inside a transaction before the server ends it and rolls back (`0` for none; MySQL has no such setting) ([Database](database.md#transactions-left-open)) |
| `DB_TERMINATE_ORPHANED_SESSIONS` | `true` | Whether the server ends the database sessions of a worker isolate (`APP_ISOLATES` above 1) or an embedded worker that it kills or that crashes; set `false` behind ProxySQL, MaxScale or PgBouncer in transaction or statement mode ([Database](database.md#transactions-left-open)) |
| `DB_LOG_CONNECTIONS` | `false` | Whether a database connection that opens or closes is logged, at `debug`; since 1.31.0, before which both lines were always written |
| `CACHE_STORE`, `CACHE_PREFIX` | `process`, `<app name>_cache_` | Cache store (`process`, shared by the isolates of a server through its coordinator, JSON-shaped values crossing as JSON, typed ones as objects; `memory`, in each isolate; `file`, `database`, `redis`; Laravel's `array` is `memory`) and key prefix ([Cache](background.md#cache)) |
| `CACHE_PROCESS_MAX_ENTRIES` | `10000` | Entries the `process` store keeps for the whole server; when it is full, expired ones go first, then the least recently used, so raise it when it holds many keys that must last until they expire (per-client counters), or keep those in `database` or Redis |
| `JWT_DENYLIST_MAX_ENTRIES` | `100000` | Revoked JWT ids kept for the whole server when the cache store is in memory, in a store of their own that application keys cannot evict; when it is full expired ids are removed first, and dropping a live one logs a warning once ([Authentication](auth.md)) |
| `CACHE_PROCESS_L1_TTL` | `0` (off) | With the `process` store, how long each worker isolate reuses a value it read (`250ms`) before asking the coordinator again, never longer than the value's own TTL; sessions of the `cache` driver always ask it. A value that is not plain JSON (a `List<String>`, an object) is then shared within an isolate, not copied: do not change it after you cache or read it |
| `CACHE_LIMITER` | coordinator | Cache store for rate limits (Laravel's `cache.limiter`); `database` shares them between machines, with one statement per attempt |
| `QUEUE_CONNECTION` | `sync` | `sync`, `memory`, `database` or `redis` ([Redis](redis.md)) |
| `QUEUE_UNIQUE_LOCK_STORE` | `database` or `redis` with that queue, else `process` | Cache store of unique-job locks; `queue:work` processes must reach it |
| `QUEUE_SIGNAL_STORE` | `file` with the database queue, else the lock store | Cache store of `queue:restart` and `queue:pause` signals; `database` reaches workers on every machine |
| `HASH_DRIVER`, `BCRYPT_ROUNDS` | `bcrypt`, `12` | Password hashing (as Laravel) |
| `HASH_CONCURRENCY`, `HASH_QUEUE`, `HASH_QUEUE_TIMEOUT` | what the isolates the VM runs at a time leave, at most each HTTP isolate's share of the processors (2 with several, when that is less and the processors and the VM allow it) ([Deployment](deployment.md#isolates-that-run-at-the-same-time)), `1024`, `30s` | Hashes run at once (in warm isolates), hashes waiting, and how long one waits before a `503` ([Hashing](auth.md#hashing)) |
| `LOG_LEVEL`, `LOG_STACK` | `debug`, `console` | The lowest level written, and the channels, comma separated (`json` for production); the names are below |
| `HTTP_ACCESS_LOG` | `true` | One `info` line per request (method, path, status, time); `false` when a proxy in front already logs requests. Console, JSON and daily file output never blocks a worker: past 8 MiB waiting, lines are dropped and counted (`log_lines_dropped_total`) |
| `TRUSTED_PROXIES` | unset (none) | The proxies whose `X-Forwarded-*` headers are trusted: addresses and CIDR ranges, comma-separated, or `*` for every peer; mounts `TrustProxiesMiddleware`; a bad value stops the boot, since 1.30.0 ([Deployment](deployment.md#behind-a-load-balancer)) |
| `TRUSTED_HEADERS` | all | The forwarded headers taken from a trusted proxy: `for`, `proto`, `host`, `port`, or `aws-elb` (`for,proto,port`), since 1.30.0 |
| `REQUEST_ID_TRUST_HEADER` | unset (off) | The header a trusted proxy sends its request id in (`X-Request-Id`), which then becomes the request's id: only from a peer `TrustProxiesMiddleware` trusts, only 8 to 128 of `A-Za-z0-9._-`, since 1.29.0 ([Operations](operations.md#request-ids-and-trace-context)) |
| `SHUTDOWN_TIMEOUT`, `HTTP_REQUEST_TIMEOUT` | `30s`, `30s` | Graceful shutdown and handler timeouts |
| `HTTP_CANCEL_ON_TIMEOUT` | `observe` | What happens to the work of a request answered `503` at its timeout: `observe` lets it run on, and logs and counts what it waited on; `enforce` also cancels it ([Operations](operations.md#requests-past-their-timeout)), since 1.31.0. `dartisan new` writes `enforce` into `.env`. Any other value stops the boot |
| `SHUTDOWN_DRAIN_DELAY` | `0s` | How long a stop keeps accepting connections, `/up/ready` answering `503`, before it closes the port: set it to the health-check interval of the proxy or load balancer, so a request it sends before noticing is answered rather than reset ([Operations](operations.md#graceful-shutdown)) |
| `SHUTDOWN_REPORT_FORCED` | `false` | `true` ends the server with exit code 13 instead of 0 when a stop cut requests or jobs off at the end of `SHUTDOWN_TIMEOUT`, since 1.36.0 ([Deployment](deployment.md#graceful-shutdown-and-rolling-deploys)) |
| `SERVER_SWAP` | `false` | `true` lets a server of one process [swap to a new release](deployment.md#one-process-that-can-swap) on `SIGHUP`, as one of `APP_PROCESSES` does: a second process starts it, and the proxy lists `APP_PORT` and `APP_PORT + 1`, since 1.36.0 |
| `SERVER_READY_TIMEOUT` | `30s` | How long a worker isolate (`APP_ISOLATES` above 1) or a process of `APP_PROCESSES` may take to boot and be ready, at the start, after a restart and in a swap; longer than 0 ([Deployment](deployment.md#concurrency)) |
| `SERVER_MEMORY_WARN_PERCENT`, `SERVER_MEMORY_RESTART_PERCENT`, `SERVER_MEMORY_FAIL_READINESS` | `80`, `0` (off), `false` | From this part of the container's memory limit on, the server logs a warning, drains and exits with code 12 to be started again (`APP_PROCESSES`: replaces one process), and, only with other instances, fails `/up/ready` from the warning on, since 1.31.0 ([Operations](operations.md#near-the-memory-limit)) |
| `MEMORY_GIVE_BACK` | `true` | The server, `queue:work`, `schedule:work` and `horizon` have glibc give the memory of large buffers back to the system once it is free; `false` leaves glibc as it is, since 1.36.0 ([Deployment](deployment.md#vps-with-systemd-and-caddy)) |
| `HTTP_IDLE_TIMEOUT` | `60s` | A keep-alive connection idle this long between requests is closed by the server. On `dart:io` it also ends a connection whose request head is not complete, after 1 to 2 times the setting: put a [reverse proxy](deployment.md#topology) in front, or lower it. Within a request, a body the application does not read is not waited for: the server answers at once (after up to 1 s for a body of at most 256 KiB, to keep the connection) and closes the connection if the body has not arrived. A client that takes nothing of such an answer is disconnected after `HTTP_SEND_TIMEOUT`, or after this setting when that is `0`; of one up to 64 KB after a second |
| `HTTP_SEND_TIMEOUT` | `300s` | A client that takes nothing of its answer for this long, while some of it waits, is disconnected, and its request ends, since 1.37.0; `0` for no limit. It counts from the last byte the client took, not from the start of the answer. What the server's system has taken and the client has not confirmed waits too, so such a client is not kept by a stream that goes on in small pieces. A stream of which the client has all is not disconnected, however long its source is quiet, nor a WebSocket, which has [limits of its own](responses.md). A client's system may confirm megabytes at a time, on Windows 2 MiB, and nothing in between: with 300 seconds a client that takes less than about 7 KB a second can be disconnected, and a shorter setting disconnects faster ones. The server looks once a second and counts its looks, so it usually disconnects up to two seconds later than the setting says, and later still when the isolate is busy. In our runs a client on Windows that read 16 KB/s went 68 seconds without confirming a byte, one that read 8 KB/s three and a half minutes. On `dart:io` it holds on Linux alone, the one system that tells how many bytes arrived (before 4.6 not for a client that has no room left): elsewhere a client that takes nothing is waited for, except with an answer held in memory (no stream, no file) of more than 64 KB that does not wait for the rest of the request's body: one that the application did not read and that has not arrived, or one that was refused while it was read. Each one whose answer `dart:io` ends for this is logged as `Failed to write response` and counted in `http_response_write_failures_total`. An answer that the server's system has taken whole, which can be megabytes, counts as written and its request is over, whatever the client takes of it after that; the access log has the status that was sent, such as `200`, and the core neither logs nor counts it. The core of the native engine takes `HTTP_NATIVE_SEND_TIMEOUT` first ([Deployment](deployment.md#daravels-own-core)); `relic` has no such setting |
| `HTTP_MAX_BODY` | `52428800` (50 MiB) | The body limit every request starts with (`413` above it; `0` for none). JSON and form bodies get a lower one of their own, below. `BodyLimitsMiddleware` never exceeds it; a route's `bodyLimit` may |
| `HTTP_MAX_JSON_BODY` | `1048576` (1 MiB) | The largest JSON body (`application/json` and `+json`), since 1.28.0; never above `HTTP_MAX_BODY`. `BodyLimitsMiddleware` replaces it with its own limit (also a larger one, but never above `HTTP_MAX_BODY`); a route's `bodyLimit` replaces them all and may be larger than `HTTP_MAX_BODY`. `0` gives JSON no limit of its own (only `HTTP_MAX_BODY`), as before 1.28.0: one large body then makes a worker parse and validate all of it (see the release notes) |
| `HTTP_MAX_FORM_BODY` | `1048576` (1 MiB) | The same for `application/x-www-form-urlencoded` bodies |
| `HTTP_MAX_INPUT_VARS` | `1000` | Maximum nonempty pairs in the query string and URL-encoded form, counted separately; excess input is refused with `400` when read. `0` for no limit: the fields of one form can then take the server long; a negative value is an error at boot. Multipart uses `HTTP_MULTIPART_MAX_PARTS` instead |
| `HTTP_JSON_MAX_DEPTH` | `512` | The depth of a JSON body, with the meaning of PHP's `json_decode` `$depth`, so a body reads as in Laravel: arrays and objects nested 511 deep are read, 512 or deeper give no input at all (validation runs on empty input, a `422` for `required`), not a `400`. Counted on the bytes before decoding; form and multipart bodies are not affected. A malformed JSON body is a `400` (`Malformed JSON body`), a deliberate difference: Laravel reads it as no input. So is, since 1.34.1, one with an object whose keys collide in a map far beyond chance; for such text that an application decodes itself there are `decodeUntrustedJson(bytes)` and `decodeUntrustedJsonText(text)`. `0` for none |
| `HTTP_MAX_HEADER_BYTES` | `32768` (32 KiB) | The request line and headers together; above it `431 Request Header Fields Too Large` before routing, for a WebSocket handshake too (`0` for none). It bounds what the application parses, not what `dart:io` reads (up to 1 MiB) |
| `HTTP_MAX_HEADER_LINE_BYTES` | `16384` (16 KiB) | One header, name and value; `431` above it (`0` for none). nginx's default is 8 KiB per line |
| `HTTP_MAX_HEADERS` | `100` | The number of headers, as Apache's `LimitRequestFields`; `431` above it (`0` for none) |
| `HTTP_MULTIPART_MAX_PARTS` | `1000` | Parts of one multipart body; `400` above it (PHP keeps the parts read so far and stops; Daravel refuses). `0` for none: the parts of one body can then take the server long |
| `HTTP_MULTIPART_MAX_FILES` | `20` | Files of one multipart body, as PHP's `max_file_uploads`; `400` above it. `0` for none |
| `HTTP_MULTIPART_MAX_FIELD_BYTES` | `1048576` (1 MiB) | One field's value; `413` above it. `0` for none |
| `HTTP_MULTIPART_MAX_PART_HEADER_BYTES` | `16384` (16 KiB) | One part's header block, as busboy; `400` above it, before it is buffered. `0` for none |
| `HTTP_MULTIPART_MAX_PART_HEADERS` | `100` | Header lines of one part; `400` above it. `0` for none |
| `HTTP_MAX_QUEUE_DELAY`, `HTTP_MAX_IN_FLIGHT` | `500ms` in production, off elsewhere (`0` or `off` turns it off), off | [Load shedding](deployment.md#load-shedding): `503` for a request that would wait this long for its worker, but for a [burst](deployment.md#a-burst-and-a-storm) that is soon over; while the worker's queries keep waiting this long for a pooled database connection; or above this many requests at once |
| `HTTP_MAX_CONCURRENCY` | `auto` | [Handler concurrency](deployment.md#handler-concurrency): the most requests whose handler one worker runs at once; the others wait their turn. `auto` lets each worker set it, and the limit it sets no longer counts a handler that was given 100 connections (its upper bound still does); a number fixes it, `0` or `off` turns it off |
| `DARAVEL_ENGINE` | `io` | What reads and writes HTTP: `io` is `dart:io`; `native` is the [native engine](deployment.md#native-http-engine-experimental) of `daravel_native`, experimental, once the application registers it with `withNativeEngine()`. Any other value stops the start. Its own settings, `HTTP_NATIVE_BACKEND` (not set: `core` where the build has its library, else `relic`), `HTTP_NATIVE_CHUNKED_BODIES` (`false`), `HTTP_NATIVE_INLINE_BODY` (1 MiB), `HTTP_NATIVE_MAX_CONNECTIONS` (`0`, no cap) and `HTTP_NATIVE_SEND_TIMEOUT` (not set: `HTTP_SEND_TIMEOUT` counts), are described there |
| `HTTP_COMPRESS_OFFLOAD_WAIT` | `2s` | How long a body of 1 MiB or more waits for a worker isolate of `CompressResponseMiddleware`, a new one's start included; past it the body is sent uncompressed. `0` never waits for a busy worker, only for one it starts, however long that takes ([Compression](responses.md#caching-and-compression)) |
| `SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER` | `false` | Queue worker and scheduler in the server process |
| `SERVER_EMBED_QUEUE_WORKERS` | none (one worker on `SERVER_EMBED_QUEUES`) | [Embedded queue workers](deployment.md#one-process-embedded-queue-and-scheduler) per group of queues: `webhooks,messages;media*2` |

`LOG_CHANNEL` (`stack`) and `LOG_STACK` take these names:

| Channel | Writes |
|---|---|
| `console` | Lines to read: warnings and above to stderr, the rest to stdout |
| `json` | A JSON object per line, to stdout |
| `daily` | `daravel-2026-12-28.log` in `LOG_PATH` (`storage/logs`), a JSON object per line, a file a day, `LOG_DAILY_DAYS` (`14`) of them |
| `single` | `daravel.log` in `LOG_PATH`, one file that grows until something rotates it (`logrotate`); since 1.35.0 |
| `stderr`, `errorlog` | As `console`, but every level to stderr; since 1.35.0 |
| `stack` | To all of `LOG_STACK` |
| `null` | Nothing |

The other names of Laravel's `config/logging.php` do not stop the boot since
1.35.0. `emergency` is `single`. Daravel has no `slack`, `papertrail` or
`syslog`: beside a channel that writes they are left out, otherwise their lines
go to stderr, and a warning at boot says which. `LOG_STDERR_FORMATTER` and the
`LOG_SLACK_*` variables are not read.

`dartisan doctor` checks the configuration and the database connection;
`doctor --production` treats warnings as failures and requires
`APP_ENV=production`, since the checks that only apply there would
otherwise be skipped. Under `APP_ENV=production` a missing `APP_KEY` is an
error (the server does not start without one), `HASH_VERIFY=false`, `BCRYPT_ROUNDS` below 10, `HTTP_MAX_BODY=0`, `HTTP_MAX_JSON_BODY=0` or `HTTP_MAX_FORM_BODY=0` (without `BodyLimitsMiddleware`) and `HTTP_JSON_MAX_DEPTH` at `0` or above 1 024 (a JSON body a few thousand levels deep can overflow the stack) are warnings, and a
plain-`http` `APP_URL`, `HASH_DRIVER=pbkdf2` and secrets in a plain `.env`
are notes. A default guard (`AUTH_GUARD`, `token` when unset) that `withAuth` does
not register is a warning, and a note with `--production`. Connection pools
that can open more than 80% of the server's `max_connections` are a warning.
Tuning advice (one isolate on a machine with more cores, `LOG_LEVEL` below
`warning`, a SQLite file shared by several isolates) is printed as `[note]`
and never fails; so is a missing `.env` when `APP_ENV` comes from the OS
environment, as in a container.
