# Laravel coexistence

Daravel's product goal is that a Laravel app and a Daravel app can run side
by side on the same database, and that a codebase can move in either
direction. That works because the formats both sides read and write are
Laravel's, and the **conformance suite** locks them:

- `packages/daravel/test/conformance/` runs every contract below against
  the framework (`dart test --tags conformance`);
- the fixtures cite the Laravel 13 / Sanctum 4 source they come from (Laravel
  10 to 12 write the same formats)
  (`packages/daravel_test/lib/src/conformance/`), and the validation
  messages are generated from Laravel's `lang/en/validation.php`
  (`dart run tool/conformance/sync_laravel_messages.dart`);
- applications get the same matchers from
  `package:daravel_test/conformance.dart`.

## Settings for a shared database

```dotenv
APP_KEY=base64:...        # the same key as the Laravel app
```

That is all: Daravel's defaults are Laravel's, `APP_CIPHER=AES-256-CBC`
and `HASH_DRIVER=bcrypt` (see [Hashing](auth.md#hashing) and
[Encryption](auth.md#encryption)). If the Laravel app changed them, set the same values.

### Older Laravel versions

Laravel 10, 11, 12 and 13 send the same validation messages, 422 summary
and 404/405 messages, so they need nothing more. For an application on an
older Laravel, whose clients may show these strings or compare them, set
its major version:

```dotenv
COMPAT_LARAVEL_VERSION=8
```

| `COMPAT_LARAVEL_VERSION` | Validation message | 422 `message` | Unknown route (404) | Wrong verb (405) |
| :-- | :-- | :-- | :-- | :-- |
| `10` to `13` (default `12`) | `The email field must be a valid email address.` | first error + `(and N more errors)` | `The route api/x could not be found.` | `... not supported for route api/x. ...` |
| `9` | `The email must be a valid email address.` | as 10 | as 10 | as 10 |
| `8` | as 9 | `The given data was invalid.` | empty | `... not supported for this route. ...` |

Messages the application sets itself (`messages:` or translations) are
used as they are. `Response.json(data, phpCompatible: true)` writes the
bytes PHP's `json_encode()` would (`\/`, `\u` escapes, `[]` for an empty
map), for clients that compare or sign a response body.

The paginators follow the version too: `page` in each link of `paginate()`
and `current_page_url` of `simplePaginate()` are written from 12,
`next_cursor` and `prev_cursor` of `cursorPaginate()` from 9
([Pagination](database.md#pagination)).

Model JSON needs no version switch: Laravel 8 to 13 serialize a model the
same way, and `Model.toJson` follows them. An `appends:` entry that names
an existing attribute replaces it in place (same key position), and a
`datetime:FORMAT` cast, `Cast.dateTimeFormat('Y-m-d H:i:s')` in Daravel,
is written in that PHP `date()` format in UTC, as Laravel writes a
formatted `created_at` (it serializes timestamps to UTC before formatting
them). Dates without a format stay ISO-8601 UTC (`Carbon::toJSON()`).

## What is shared, and how

| Area | Contract |
| :-- | :-- |
| `migrations` table | `id`, `migration`, `batch`; framework migrations use Laravel's names (`0001_01_01_000001_create_cache_table`, ...) |
| `users` | Laravel 13 skeleton columns |
| `cache`, `cache_locks` | Laravel 13 schema, including the `expiration` indexes. Values are not shared: see below |
| `jobs`, `job_batches`, `failed_jobs` | Laravel 13 schema |
| `personal_access_tokens` | Sanctum 4 schema; tokens `{id}\|{40 chars}{crc32b}`, SHA-256 stored; `tokenable_type` = `App\Models\User` |
| `notifications` | Laravel 13 schema; `type` `App\Notifications\...`, `notifiable_type` the model's morph alias or `morphClass`, `data` JSON ([Mail](mail.md)) |
| `features` | Pennant's schema and scope serialization ([Feature flags](feature-flags.md)) |
| Broadcasting | Laravel Reverb's Pusher protocol: Echo connects to Daravel, `/broadcasting/auth` signs as Laravel does, Laravel broadcasts through Daravel and Daravel through Reverb, notifications on `private-App.Models.User.{id}` ([Broadcasting](broadcasting.md)) |
| Passwords | bcrypt `$2y$` both ways (argon2id hashes need PHP's argon2 support) |
| `Crypt` strings | `base64(json{iv, value, mac, tag})`, AES-256-CBC + HMAC or AES-256-GCM |
| JSON errors | 401/403/404/405/413/422/429/500 bodies and messages, see [Responses](responses.md) |
| Pagination | `paginate`, `simplePaginate`, `cursorPaginate` bodies, link window, cursor encoding |
| Resources | `{data}`, `{data, links, meta}` |
| Dates | `2026-01-02T03:04:05.000000Z` |
| Routes | `apiResource` names, URIs and parameters |
| Signed URLs | relative ones (`absolute: false`, `signed:relative`): HMAC-SHA256 of the path and query keyed with `APP_KEY` as written; `APP_PREVIOUS_KEYS` verify ([Routing](routing.md#signed-urls)) |

**Adding a Laravel to a Daravel project.** `dartisan new` makes `users` in a
migration with the name of Laravel's, so `php artisan migrate` takes its own for
done, and `password_reset_tokens` and `sessions`, which that one makes as well,
are missing. Give the Laravel application a migration that makes them, with the
`Schema::create` calls of its `0001_01_01_000000_create_users_table`, before it
resets a password or keeps sessions in the database (its default). Let it ask
`Schema::hasTable` for each of the two first, and let its `down()` drop nothing:
on an empty database Laravel's own migration has made them already, and
`sessions` may be the one of `CreateSessionsTable`.

**Tables that Laravel has made.** `dartisan migrate` keeps those that it finds,
such as `personal_access_tokens` and `features`, whatever the name of the
migration that made them (`php artisan install:api` gives it the date of that
day). One of an older release may lack a column that is used here. Each `migrate`
says so on stderr, with the `ALTER TABLE` that adds it, until it is there:

| Table | Without | Until then |
|---|---|---|
| `personal_access_tokens` of Sanctum 2 | `expires_at` | `Auth.issueToken` fails |
| `failed_jobs` of Laravel 7 and older | `uuid` | a job that fails cannot be recorded |
| `activity_log` of Spatie's 3.x | `event`, `batch_uuid` | nothing can be logged |
| `activity_log` of Spatie's 5.x | `batch_uuid` | nothing can be logged |
| `media` of Spatie's 8.x and older | `generated_conversions`; up to 7.x also `uuid`, `conversions_disk` | no file can be added |

The columns are added empty. What Laravel's package wants in them for the rows
that are there is in its own upgrade guide.

**Rolling back.** `dartisan migrate:rollback` and `migrate:reset` pass over the
migrations of Laravel's, as `php artisan` does with Daravel's, and those stay
recorded. When a table goes that one of them has added a column to, that column
does not come back with the table: `php artisan migrate` takes its migration for
done. So roll back Laravel's migrations first.

A migration that both know by the same name is one migration for both, and a
rollback here takes its tables away too. **`users` goes with all its rows**;
the tokens, the features, the tables of the cache, the queue and the others
that [may be Laravel's](database.md#migrations) stay while they have any. A
token, a session and a feature know their user by the id, and a new `users`
begins at 1 again: empty their tables with it, or they count for whoever gets
that id. The name is no longer recorded then, and `php artisan migrate` would
stop at the table: run `dartisan migrate` first, which keeps the table and
records the name again.

## Deliberate differences

| Laravel | Daravel | Why |
| :-- | :-- | :-- |
| `HASH_VERIFY` rejects any other driver | accepts bcrypt and argon2id across a switch | Lets `rehashPasswordIfRequired` upgrade old hashes (see [Hashing](auth.md#hashing)) |
| JSON escapes `/` and non-ASCII (`\/`, `é`) | plain UTF-8 | Equivalent after decoding; cursors use PHP's escaping |
| Every `api/*` route answers other origins (`Access-Control-Allow-Origin: *`) | none, until `CorsMiddleware` names them | A browser client on another origin needs it before its endpoint moves ([Security](security.md)) |
| Every response has `Cache-Control: no-cache, private` unless it sets its own | only what the handler or `cache.headers` sets | A proxy or browser in front may store what it did not store before |
| A JSON body that does not parse is no input (then a 422, or nothing) | `400` | The client learns what is wrong |
| Redirects to a path of the application are absolute (`http://shop.test/me`) | as written (`/me`) | Clients resolve both to the same URL |
| `$model->with(...)` | `with_(...)` | `with` is reserved in Dart |
| URL rule accepts any length | rejects > 8 192 chars | Bounded validation time (security suite) |
| `QueryException` writes the bindings into its message | keeps the `?` placeholders | Values (password hashes, emails) stay out of logs; they are in `bindings` |
| A unique job with `uniqueFor` 0 is locked forever | locked for 365 days | A lock left behind by a crash expires |
| A savepoint released and then rolled back with its parent keeps the lock of a unique job it dispatched until `uniqueFor` | gives the lock back | The rollback undid the dispatch |

Validation also differs from Laravel: `ValidationException` is an
`HttpException`, plain `boolean` accepts more (a known deviation), a request value in a message
is cut at 255 characters, and placeholders are read from the template only
(see [Validation](validation.md#where-daravel-differs-from-laravel)).

## Where Dart differs from PHP by design

Some Laravel idioms cannot exist in an AOT-compiled, statically typed
language. Daravel keeps the intent and changes the mechanism:

| Laravel (PHP) | Why it cannot carry over | Daravel |
| :-- | :-- | :-- |
| Synchronous I/O: `User::find(1)` | Dart runs I/O on an event loop | `await User.query().find(1)` |
| Magic properties and methods (`__get`, `__call`) | No reflection in AOT binaries (`dart:mirrors` is unavailable) | Typed accessors written by `dartisan make:model` / `model:sync` |
| Autoloading and folder scanning | The AOT compiler drops code that `main()` never imports | Explicit registries in `bootstrap/`, maintained by `make:*` and checked by `dartisan lint` |
| Injected controller parameters (`store(StoreRequest $r, User $u)`) | Signatures cannot be introspected at runtime | Handlers take a `Request`; `FormRequest.run`, `request.param<T>()` and route model binding |
| One `array` type and loose comparison | Sound null safety; `List` and `Map` are distinct types | Typed `ValidatedData`, maps and lists |
| `eval` and queued closures | No compiler in the binary; closures cannot cross processes | Jobs are `Job` classes registered in `bootstrap/jobs.dart` |
| Server-driven reflective UI (Livewire, Filament, Nova) | Depends on reflective property hydration | Flutter (web, mobile, desktop) or an SPA over the JSON API |

## Not shared yet

**Cache values.** Both frameworks can use one `cache` table, but Laravel stores
`serialize()` text and Daravel JSON. A value the other side wrote is a cache miss
here (under a key of the JWT denylist or of `.idempotent()`, which only Daravel
writes, it refuses the request; the entry of maintenance mode is
[read](deployment.md#several-servers)), but Laravel answers one that Daravel wrote
with an error (`unserialize(): Error at offset 0`), and with the same key each
would overwrite the other's value. The locks of queued jobs (unique jobs, `WithoutOverlapping`,
debounce) are cache entries too, under Laravel's own key names
(`laravel_unique_job:<job>:<id>` after the prefix), and the two applications see
each other's locks only with the same `CACHE_PREFIX`. So the prefix is a choice
for now. Different prefixes keep the values apart, but the same unique job can
then be pending in both applications at once. The same prefix shares the locks,
and the two applications then overwrite each other's values under equal keys.

The lock keys after the prefix are Laravel's:
`laravel_unique_job:<displayName>:<uniqueId>` for a unique job,
`laravel-queue-overlap:<displayName>:<key>` for `WithoutOverlapping`
(`laravel-queue-overlap:<key>` when it is shared) and
`laravel_debounced_job:<displayName>:<debounceId>` for a debounced job.
`<displayName>` is the job's `displayName`, so the two applications share
a lock when that is the class name of the Laravel job. Laravel names the
unique lock of a job class that defines `displayName()` by the XXH3-128
hash of that name; set `Job.uniqueKeyHashesDisplayName` on the Daravel job
to do the same. Code that reads these keys itself builds them with
`QueueLockKeys`. Since 1.31 they are the only names of unique and overlap
locks; a debounced job is also written under its old name, for workers of 1.28
to 1.30 during a deploy. The releases before
1.28 used names of their own, and 1.28 to 1.30 took both. So a rolling
deploy from 1.27 or earlier goes through one of those first, and every job
queued by 1.27 or earlier finishes, delayed ones included, before 1.31
follows; or the queue is drained before the deploy. Otherwise the old and
the new instances do not see each other's locks: a unique job may be queued
twice, and a debounced one may run twice or not at all. From 1.28 to 1.30,
upgrade what dispatches jobs before the workers. Workers of 1.30 or earlier
run every dispatch of a debounced burst that a later release made, not only
the newest, until they are upgraded too, and a burst dispatched by both can
run once for each; in rare cases, on a lock store other than `database`, only
the older of two dispatches made at once runs.

**Rate limits.** The `throttle` middleware and `RateLimiter` of each application
keep their own counts, also on one cache store: a limit of 5 logins a minute is
5 in each while both answer that endpoint. Let one of them answer it, or count
with [`Redis.throttle`](redis.md), which both share.

**Queues.** Both frameworks can use one `jobs` table, but each runs only its
own jobs: Laravel's payloads carry a PHP-serialized command and Daravel's a
registered Dart job. Daravel workers recognise Laravel jobs and skip them
without touching them (no reservation, `attempts` unchanged, logged once), so
a Laravel worker still processes them. Laravel workers cannot do the same for
Daravel jobs, so give Daravel its own queue names, for example
`Queue.dispatch(job).onQueue('daravel')` with `dartisan queue:work
--queue=daravel`, and keep Laravel's `queue:work` on its own queues.
Both can also use one `failed_jobs` table: `queue:retry` on either side puts a
job of the other back on its queue. Daravel keeps the payload that Laravel
wrote, but for the attempts and the retry window, which start again as with
Laravel's own `queue:retry`; it adds the length of the window as
`daravel:retryWindow`. The window starts again only for a job of Laravel 12 or
later: its length is told from `createdAt`, which earlier payloads do not have,
and comes out too long for a job that Laravel itself has retried before. Laravel
writes the payload of a Daravel job anew from PHP arrays, where an empty object
in the job's data (`{"options": {}}`) becomes an empty list, so let `fromJson`
take both. Daravel puts back only a job whose connection is a `jobs` table here;
retry one of Laravel's on Redis or SQS with `php artisan queue:retry`.

The [parity table](parity.md) lists every mapped API and what is missing.
**Model events.** An observer or listener runs in the application that writes.
What one application does on `created` or `deleted` does not happen for a row
the other writes.

To move an application over endpoint by endpoint, see
[Migrating from Laravel](migrating-from-laravel.md).
