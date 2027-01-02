# Upgrading to 1.38

This page is for an application that runs on Daravel 1.37.x and moves to
1.38. It names what needs a hand first, and what can surprise. Each item begins
with what to do or what is so now, and concerns you only when you use what it
names. The complete list is under "Upgrading can change what an application sees"
in the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md);
read there the notes of the add-on packages that you use. 1.38 requires Dart 3.14
or later, as 1.37 does. An application still on 1.36 does
[Upgrading to 1.37](#upgrading-to-137) below first; you can then move to 1.38 in
one step.

Look at these first. No compiler and no start reports them:

- **Queued mailables that name a `queue` or `connection` of their own.** They go there
  from `queue(...)` and `later(...)` too, and are not sent where no worker takes that queue
  ([below](#138-what-gives-another-result-without-an-error)).
- **A `Cast.enumeration` attribute that is set to what a client sent, without a validation.** A value
  that its enum does not have is a `500` ([below](#138-what-fails-while-it-runs)).
- **`dartisan down` in a deploy script.** It holds the queue workers and the scheduler as
  well ([below](#138-what-gives-another-result-without-an-error)).
- **A script that starts the new server before it stops the old one**, with `APP_PROCESSES`
  above 1 or `SERVER_SWAP=true`. The new one ends
  ([below](#138-what-can-stop-the-start)).

1.38 has no new setting that you must add. It refuses some values that 1.37 took
([below](#138-what-can-stop-the-start)), and `dart fix` has nothing to do for it.

## The steps

1. Update the tool, move the packages, and let the tools find what they can:

   ```bash
   dartisan self-update     # the notes of `upgrade` are those of its own version
   dartisan upgrade         # moves every Daravel package, names what to look at
   dart fix --apply
   dart analyze
   dartisan lint
   dart test
   dartisan doctor
   ```

   By hand, name `^1.38.0` in `pubspec.yaml` for `daravel` and for every other
   Daravel package, all of them together, and run `dart pub upgrade`.
2. Repair what these commands name. `doctor` makes every singleton of the
   application, so run it where the database and Redis of your `.env` answer.
3. Go through the lists below. The searches are `git grep`, which works the same
   in every shell and looks at the files git tracks, so not at `.env`. A search that
   finds nothing means the item does not concern you, unless the item says otherwise.
4. If your project has an `AGENTS.md` made by Daravel, run
   `dartisan mcp:install` again: the file names the version the project uses.
5. Run `dartisan doctor --production` with the settings of the server before the
   deploy: on the server, or with a copy of its `.env`. With `APP_ENV=local` it always
   fails, since it leaves out most of what it is for. 1.38 has no migration of its own.
6. Restart the server with the first deploy of 1.38, also where a deploy swaps it
   otherwise (`serve:swap`, `SIGHUP`, `systemctl reload`):

   ```bash
   sudo systemctl daemon-reload     # when the unit file has changed
   sudo systemctl restart api api-queue api-schedule
   ```

   A swap replaces the processes of the server and not their supervisor, which has
   mends of its own in 1.38.

## What changes in 1.38

### 1.38: what can stop the start

- **Stop the old server before you start the new one, or use `serve:swap`**, with
  `APP_PROCESSES` above 1 or `SERVER_SWAP=true`. A start beside a server of the same
  application on this machine, with the same `APP_PORT` and `storage/`, fails after 2 seconds
  and names the pid of the other one. It waited 12 seconds for the port and failed then, or
  came up beside it. One that is stopping is waited for as before, so
  `systemctl restart` needs nothing.
- **Give two containers that share `storage/` a host name each, or an `APP_PORT` each**,
  where they run such a server and were given the same host name. They count as one machine,
  and the second does not start, unless the server has the same pid in both, such as 1.
- **Write the numbers of `queue:work` as digits alone**, in the unit files, the Supervisor configuration
  and the schedule (`git grep -nE "queue:work.*--(memory|tries|timeout|sleep|max-jobs|max-time)"`):
  `--memory=128`, not `128M`, and `--max-time=3600`, not `1h`. A worker with a number that is none ran
  without that limit, and nobody was told; now it says so and ends with exit code 64 before its first job.
  `--sleep` and `--max-time` take a fraction of a second, `--sleep=0.5`.
- **Write `AUTH_TOKEN_EXPIRATION` as a number of minutes, or `0` for no lifetime.** One below 0 stops the start:
  `pruneExpired()` took every token for expired. So does one above 500000000 (about 950 years), the most that is
  taken. With `0`, which was refused to every token and pruned them all, tokens count until their own `expires_at`
  now, as in Sanctum; the same goes for `expiration: Duration.zero` of a guard made in Dart.
- **Look for a job timeout of `0`** (`--timeout=0`, `Duration.zero` in `Job.timeout` or a Horizon plan). It is no
  limit now, as in Laravel: a job that hangs keeps its worker; under Horizon, on a queue driver of your own that is
  no `ExtendingQueueDriver`, it still ends with its reservation. A job with `0` failed at once before, and is in
  `failed_jobs`: look whether its handler did the work before you run `queue:retry`.
- **Write the database timeouts as whole seconds** (`DB_CONNECT_TIMEOUT`, `DB_QUERY_TIMEOUT`,
  `DB_IDLE_TRANSACTION_TIMEOUT`): `30`, not `30s` or `1.5`. Another value stops the start on PostgreSQL, MySQL and
  MariaDB. It was passed over: the default counted, and for an idle transaction none.
- **Write `JWT_DENYLIST_MAX_ENTRIES` as 1 or more, and `CACHE_MAX_ENTRIES` and `CACHE_PROCESS_MAX_ENTRIES` as 0 or
  more.** Another number stops the start. The same goes for a `CacheConfig` written in Dart. With a denylist of 0
  entries a token stayed good after its logout.
- **Write these as more than 0**: `REVERB_SCALING_POLL`, `REVERB_APP_RATE_LIMIT_DECAY_SECONDS`,
  `REVERB_APP_ACTIVITY_TIMEOUT` and `REVERB_PULSE_INGEST_INTERVAL`. With 0 the start stops now. It was a loop
  without a pause, no rate limit, and connections that closed after two seconds.
- **Give a Horizon plan with `BalanceStrategy.auto`, the default, a `balanceCooldown` of a millisecond or more, and
  `HORIZON_KILL_GRACE` 0 or more** (`git grep -n "balanceCooldown"`). Another value stops the start: it was a loop
  without a pause, and a job killed before its timeout.
- **Write `REDIS_MAX_IN_FLIGHT` as 1 or more, and `REDIS_CONNECT_TIMEOUT` as more than 0** (`daravel_redis`).
  Another value stops the start; 0 was never "no limit" there, and nothing reached Redis.
- **Write `COORDINATOR_LAG_SHED_MS` as a whole number of milliseconds, 1 or more**: `50`, not `50ms` or `0.5`.
  Another value stops the start. 0 did not switch the shedding off: it refused every broadcast between the isolates
  of a server. To refuse nothing, write a large number.
- **What no longer compiles**: a filter of your own (`extends Filter`, `daravel_teorion`) with a
  member named `parameters`. Rename yours; `dart analyze` names it.

### 1.38: what fails while it runs

- **Validate what a `Cast.enumeration` attribute is set to** (`git grep -n "Cast.enumeration("`), with
  `Rules.enumValues(Status.values)`. A text that is no name of the enum, an empty one too, throws an
  `ArgumentError`, a `500` in a request. It was saved, and read as `null` from then on. Rows that hold
  such a text are still read, as `null`.
- **Write the number of `db:backup --keep` as digits alone** (`git grep -n "db:backup"`, and the
  crontab): `--keep=14`. With `--keep=14d` the backup is made as before and no old one is deleted, but
  the command says so now and ends with exit code 64, so a scheduled one counts as failed. It ended
  with 0, and the backups piled up.
- **Write `--snapshot-hours` and `--interval` of `db:replicate` as more than 0.** With 0 it ends with exit code 64
  now and replicates nothing. Look at the start command of its service before you upgrade. `--snapshot-hours=0` made
  a generation with each sync and deleted the older ones.
- **Write the days of `activitylog:clean` as 0 or more** (`daravel_activitylog`): `--days`, and
  `ACTIVITY_LOGGER_DELETE_RECORDS_OLDER_THAN_DAYS`. One below 0 deletes nothing and ends with 1. It deleted the
  whole log.
- **On PostgreSQL, drop first what needs a table** (`git grep -nE "\.(drop|dropIfExists)\("`).
  `Schema.drop` and `dropIfExists` no longer add `CASCADE`, as Laravel never did: while a view or
  a foreign key of another table needs the table they are a `QueryException`, and the migration
  whose rollback meets one changes nothing, unless it says `withinTransaction => false`. Those that
  the same `migrate:rollback` took back before it stay so. They dropped the views and the foreign
  keys too, those of a Laravel application on the same database as well, and did not say so. Look
  at the order of the `down()` of your migrations.
- **Look at a `whereRaw` whose text is put together** (`git grep -n "whereRaw("`), before an
  `update()` or a `delete()`. With `whereRaw('')` as the only condition they are an
  `UnsupportedError`; they wrote every row. Leave it out where every row is meant.
- **Send one end of a required range** (`git grep -nE "Filter\.(range|dateRange)\("`,
  `daravel_teorion`): `?views_min=1`, not `?views=1`. The name alone was enough for `.required()`,
  and filtered nothing; it is a `400` now. The `validationRules` of a form request check the two
  ends too, and no longer the name.
- **Catch a `ConnectionException` where a call with `Http` looks at the status only.** A gzip
  answer that ends in the middle throws one, also with `sink` and `sinkToFile`, which then leave no
  file. It was a successful response with half a body ([HTTP client](http-client.md)).
- **Write `nullable` where a field with `in:null` may be null**
  (`git grep -nE "in:([^'|]*,)?null\b"`). Null counted as the text `null` there, and was let through; it is
  a `422` now, as in Laravel. `not_in:null` is the other way round: it takes null now.
- **Give a user of Redis' ACL `HGET`, and `ZRANGEBYSCORE` on the `list` engine**, when that user may run single
  commands only and runs `queue:clear` or `horizon:clear` (`daravel_redis`). Without them the command fails
  and deletes nothing. Where the unique locks are in Redis too, it needs `GET` as well.
- **`daravel_permission`: a role or a permission for a model that you have deleted** is a
  `ModelNotFoundException`, a `404` in a request. Rows were written that nobody saw
  ([Permissions](permissions.md#the-model)).
- **`dartisan mcp:app --user=<id>` ends when nobody has that id** (`daravel_mcp`). It served every
  message as a guest. Look at the settings of the desktop clients that start it.

### 1.38: what gives another result, without an error

- **Look for settings without a value**, or with `null`
  (`grep -niE "^[^#=]*=\s*[\"']?\s*(\(?null\)?)?\s*[\"']?(\s+#.*|\s*)$" .env`).
  `APP_ENV=` is `production` now: with `APP_DEBUG=true` the start stops, and `migrate:fresh` refuses to run. An empty
  directory, table, host, disk, guard or queue is its default. Move what an empty `FILESYSTEM_LOCAL_ROOT`,
  `FILESYSTEM_PUBLIC_ROOT`, `SESSION_FILES` or `LOG_PATH` left in the application's directory, or write `.` to keep it
  there. With an empty `DB_DATABASE` PostgreSQL took the database named as the user: write its name.
  - `DB_SEARCH_PATH=` beside a `DB_SCHEMA` is that schema. It was `public`: remove `DB_SCHEMA` if that is meant.
  - `QUEUE_DEFAULT=null` was a queue named `null`. Jobs that wait there need a worker with `--queue=null` once.
  - `REVERB_APP_SECRET=null` and `PUSHER_APP_SECRET=null` are no secret. The text `null` was one: write a real one,
    on the side of the clients of its API too.
  - An empty `HORIZON_PATH`, `PULSE_PATH`, `LOG_VIEWER_PATH` or `API_DOCS_PATH` is the default path. It was `/`, in
    place of the application's own page: write `/` where that is meant.
- **Look at values in quotes in the process environment**, such as those of `docker run --env-file`. The quotes are no
  part of the value any more, as in Laravel. `APP_ENV="production"` was not `production` there.
- **See that a worker takes the queue that a mailable names**
  (`git grep -nw "ShouldQueue"`): `queue:work --queue=default,mail` for one with
  `String? get queue => 'mail'`, and `queue:work redis --queue=mail` where its `connection` is
  `'redis'` as well. `Mail.to(...).queue(mail)` and `.later(...)` go by its `queue` and
  `connection`, and `queue` by its `delay` too, as `send` did already; they used the default queue at
  once. What the call itself names goes before it, each for itself: with `queue: 'default'` alone the
  mailable's `connection` and `delay` still hold.
- **Look at what runs while the application is down**
  (`git grep -nE "dartisan(\.dart)? +(down|up)\b|command\('(down|up)\b"`). After `dartisan down` a queue
  worker finishes its job and takes no new one, and a scheduled task that is due is skipped and not
  made up for, as in Laravel. So in a deploy script a `queue:work --stop-when-empty` after `down` ends
  without a job: run it before, or with `--force`. For what has to go on, there are:
  - `queue:work --force`, and `force: true` in a `SupervisorPlan` of Horizon. The embedded worker has
    no such setting: run `queue:work --force` beside the server;
  - `evenInMaintenanceMode()` on a task, such as a backup. A task that ends the maintenance itself,
    `schedule.command('up')`, needs it, or the application stays down.

  `down` does not wait for the jobs that run. What must not meet one still needs the workers stopped
  ([Maintenance mode](deployment.md#maintenance-mode)).
- **Look at `HTTP_MAX_QUEUE_DELAY` if you set it yourself, and at alerts on its warning**
  (`git grep -nE "HTTP_MAX_QUEUE_DELAY|event loop .*behind"`). Nobody is refused in a burst that
  is over within three times the limit, 1.5 seconds with the default. For refusals as early as before,
  set a third of what a burst may take. In a storm there are more `503` than before, where clients ran
  into their timeouts. The warning says `a request has waited 612ms for the event loop` or
  `one more request would wait 512ms for the event loop, behind 480 others`; it said
  `event loop 612ms behind` ([A burst and a storm](deployment.md#a-burst-and-a-storm)).
- **Look at what reads the exit code of the server.** A `bin/server` that cannot start, because its port
  is taken, say, writes `Error: ...` and ends with 1. It was a stack trace and 255. A
  `bin/server.dart` that catches such an error itself gets it only from `serveWith(createApp)`, without
  `arguments:`.
- **`queue:work --stop-when-empty` ends after a job whose database, or another store, is away**, and
  leaves the others to the next run, as Laravel's does. It took them all, and each failed.
- **Rename a message of your own for the size of an `array` or a `list`**
  (`git grep -nE "(min|max|between|size|gte?|lte?)\.string"`): `max.array` where it was `max.string`. The
  one for texts was used when a client sent a text there.
- **Send the alias of a range, or take the `.alias()` out**
  (`git grep -nE "Filter\.(range|dateRange)\("`, `daravel_teorion`). `Filter.range().alias('v')` reads
  `v_min` and `v_max` now, and no longer `views_min` and `views_max`: a client that sends those gets the
  listing without that filter. The `.withDefault(...)` of both filters had no effect either, and has
  one now ([Filters](query-filters.md#filters)).
- **Look at the output of `migrate:rollback` and `migrate:reset` in a script**
  (`git grep -nE "migrate:(rollback|reset)"`). Two things are said on stderr where the command stopped,
  or dropped a table:
  - It passes over a migration that is recorded and not in `withMigrations()`, one of Laravel's say.
  - `personal_access_tokens`, `features`, `cache`, `cache_locks`, `jobs`, `job_batches` and `failed_jobs`
    stay while they have rows, or while a migration of Laravel's that makes them is recorded; so do
    `notifications`, `sessions`, `activity_log` and `media`. An empty one that stays can be in the way of a
    later migration of Laravel's that makes it: drop it first ([Database](database.md#migrations)). After
    a `migrate:reset` that takes `users` too, empty the tokens, the sessions and the features: they
    count for whoever gets the id of their user next.
- **Read the stderr of `dartisan migrate` beside Laravel.** It names a column that a table of Laravel's
  lacks, such as `expires_at` in the tokens of Sanctum 2, with the statement that adds it
  ([Laravel coexistence](laravel-coexistence.md#what-is-shared-and-how)). Its exit code stays 0.
- **Fake in each test, or in a `setUp`, what the test must not send**
  (`git grep -nE "(Http|Mail|Notifications|Broadcast|Storage)\.(fake|preventStrayRequests)\(" -- test`).
  `refreshDatabase` takes these fakes out after the test that made them; they stayed for the rest of the
  file. Those of a `setUpAll` are there for each test.
- **What a request defers has run when a call of `TestClient` returns**
  (`git grep -nE "takeDeferred|\.defer\(|terminate\("`), as on a server. A test that took it from
  `request.takeDeferred()` finds nothing left, and one that did not fake what it needs sees it run. With
  `DARAVEL_TEST_TRANSPORT=socket` a test whose handler leaves a future that fails, and that nobody awaits, is
  red now, as it was in process.
- **A job that calls `ctx.release(delay)` and then throws waits for that `delay`**
  (`git grep -n "ctx.release("`), as in Laravel. It waited for its `backoff`, so without one it ran again
  at once.
- **JSON:API: find a shared object of a many-to-many relation once in `included`**
  (`git grep -n "JsonApiRelationship"`), in the clients too; it was there once for each parent. The
  `relationships` of each parent name it as before. And a relation that only `?include=` loaded is no
  longer among the attributes of a resource whose `toArray` is `resource.toJson()`.
- **Look at an `HttpOverrides` that sets `autoUncompress = false`** (`git grep -n "autoUncompress"`). The body of a
  gzip answer to `Http` comes uncompressed from it now. For the bytes as they were sent, register an
  `HttpClientFactory(clientFactory: () => HttpClient()..autoUncompress = false)`.
- **Release a lock whose time is `Duration.zero`** (`git grep -nE "Duration\.zero|0\.(seconds|minutes)"`), in
  `Cache.lock(ttl:)`, `WithoutOverlapping(expiresAfter:)` and `withoutOverlapping(expiresAfter:)` of a task.
  As in Laravel it is held until it is released now, or for 365 days where nobody does, after a crash say. It
  kept nobody out. The last two release it themselves.
- **Call `await store.pruneExpired()` before you read `MemoryStore.size`**
  (`git grep -nE "MemoryStore|pruneExpired"`). A full `memory` store drops what has expired in small steps
  now, so `size` can count entries that are no longer good, and `pruneExpired()` says a larger number.
- **`daravel_permission` beside Laravel: run `php artisan permission:cache-reset` once**, when the last
  server of 1.37 has stopped. Laravel hears of a change that 1.38 makes; what an older server changed
  can stay unknown to it for up to 24 hours.
- **A `MAIL_SCHEME` other than `smtp` and `smtps` gets a warning** at boot and from `dartisan doctor`. It
  counts as `smtp`, as before: `MAIL_SCHEME=tls` does not require TLS ([Mail](mail.md#configuration)).

### 1.38: new names

- **`ClearedLocksQueueDriver` and `ForeignJobException`** are new in `package:daravel`. Rename yours, or hide
  the package's name in the import, where `dart analyze` reports a clash. `QueueManager.retryFailed` throws
  the second for a failed job of Laravel's whose connection is not a `jobs` table here.
- **`isDownForMaintenance`** is a new parameter of `QueueManager`, `Scheduler` and `HorizonMaster`. Give it to one that you
  make yourself; without it `dartisan down` does not hold that one.

## Back to 1.37

Your code goes back together with the packages: `evenInMaintenanceMode()`, `force:` in a `SupervisorPlan`,
`keysFromEnv:` and the new names do not compile with 1.37.

- **On the server**, point `current` at the previous release and restart the server, the workers and
  the scheduler ([Deployment](deployment.md#vps-with-systemd-and-caddy)), not with a swap: the
  supervisor would stay the one of 1.38.
- **In the project**, put back the revision from before the upgrade, with its `pubspec.yaml` and
  `pubspec.lock`, and run `dart pub get --enforce-lockfile`. A bundle built with 1.38 must not be
  deployed any more: build again.
- **In scripts and unit files**, take `--force` out of `queue:work`, which 1.37 does not know. `dartisan down`
  stops requests only again: stop the workers and the scheduler yourself.
- **Beside Laravel, leave `migrate:rollback` alone.** 1.38 may have recorded `CreateCacheTable`,
  `CreateJobsTable`, `CreateFeaturesTable` or `CreatePersonalAccessTokensTable` for tables that Laravel made,
  and 1.37 drops those with all their rows. And its `migrate` stops at a table that a rollback of 1.38 has
  left in place.

1.38 has no migration of its own, so there is none to roll back, and no new setting for `.env`. Servers and
workers of both versions can run side by side on one database and one Redis while you change over, and while
you go back; as long as they do, `dartisan down` holds only the workers of 1.38.

## Upgrading to 1.37

This part is for an application that runs on Daravel 1.36.x, whether it stops at
1.37 or goes on to a later one. Each item begins with what to do or what is so now,
and concerns you only when you use what it names. 1.37 requires Dart 3.14 or later,
as 1.36 does. An application still on 1.36.0 reads the notes of 1.36.1 in the
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md) too, and
one on 1.35 does [Upgrading to 1.36](#upgrading-to-136) below first.

The steps are [those above](#the-steps). To stop at 1.37, name
`">=1.37.0 <1.38.0"` for every Daravel package by hand and run `dart pub upgrade`:
`^1.37.0` takes the later ones too. 1.37 has no migration of its own, and no setting
that you must change.

Restart the server with the first deploy, and do not swap it: the supervisor has mends
of its own in 1.37. With `CACHE_STORE=file`, stop all processes of 1.36 before those of
the new version start: the two do not wait for each other's locks, so for as long as
both run, two of them can take one lock, or count one hit for two.

Look at these first. No compiler and no start reports them:

- **`dartisan migrate:rollback --step=N` in a script.** It takes back N migrations,
  as in Laravel, and no longer N batches
  ([below](#137-what-gives-another-result-without-an-error)).
- **`truncate()` on PostgreSQL.** It is refused for a table that a foreign key refers
  to; it emptied the tables that refer to it as well
  ([below](#137-what-fails-while-it-runs)).
- **Routes with `throttle` and `auth` or `can`, and routes that can answer the same
  path.** The middleware run in Laravel's order, and another route may answer
  ([below](#137-what-gives-another-result-without-an-error)).
- **Stripe payments in UGX, BHD, JOD, KWD, OMR or TND.** They were charged too little
  ([below](#137-what-gives-another-result-without-an-error)).

### 1.37: what can stop the start

- **Give a command of your own named `profile` another name**
  (`git grep -n "'profile'" -- bootstrap lib`). `dartisan` has one now, and with two of
  one name no `dartisan` command runs (`Duplicate command "profile"`).
- **Give two migrations of one `name` a name each**: that of its file for the one that
  has not run. `migrate`, `migrate:rollback`, `migrate:reset` and `migrate:fresh` stop
  before they do anything; the second one never ran until now.
- **Do not define one key twice in old migrations**: `table.unique(['email'])` after
  `.unique().change()`, or an `ADD PRIMARY KEY` after `table.primary([...])`. The first of
  the two makes the key now, so the second fails on a new database (CI, `migrate:fresh`).
  Take one of them out.
- **Use the `database` or `redis` queue with an embedded scheduler.** `--embed-scheduler`
  (`SERVER_EMBED_SCHEDULER=true`) does not start with `QUEUE_CONNECTION=memory` or
  `QUEUE_UNIQUE_LOCK_STORE=memory`: the jobs of the schedule were lost there.
- **Register a queued listener once.** The same one in two calls of `withEvents` stops the start
  (`Queued listener [...] is registered twice.`); only the last call counted.
- **Put what the route bindings follow before `can` in `m.priority([...])`**
  (`git grep -n "priority(\["`). The other way round the policy got the id in place of the
  model and answered `403` to everybody; the start names the route now.
- **Write a number from 0 to 1 in `UPSTREAM_SHADOW_SAMPLE`** (`0.01`). `1%` and `0,01` were
  taken for unset.
- **With `APP_PROCESSES` or `SERVER_SWAP`, let the server serve before the deploy swaps
  it.** A `SIGHUP` or `serve:swap` that comes earlier is refused, and a server whose port
  another program has does not start.
- **`CreatePermissionTables` of `daravel_permission` throws** where `permissions` is there
  and another of its tables is not, or, on MySQL and MariaDB, a foreign key of theirs. It
  names what is missing.
- **What no longer compiles**: a `switch` over `SchemaDifferenceKind` without a case for
  `missingKey` and `extraKey`, and a model that overrides `loadMissing` with a
  `List<String>` (it is a `List<Object>`). `dart analyze` names both.

### 1.37: what fails while it runs

- **Write `truncate(cascade: true)` where the tables that refer to this one are meant too**
  (`git grep -n "truncate("`). On PostgreSQL `truncate()` no longer adds `CASCADE`, which
  Laravel does: a table that a foreign key refers to is a `QueryException`, and nothing is
  emptied. Look first at what such a call has emptied until now.
- **Select the ordered column of a join, and one of the same name under an alias**:
  `select(['posts.id', 'authors.id as author_id'])`. `cursorPaginate()` over a join is a
  `CursorOrderError`, and `chunkById()` a `StateError`, where the rows hold another table's
  column under that name; they went on from the wrong value.
- **Look at `DB.transaction(timeout:)` around long work.** A body that ends after its time
  is rolled back also when it kept the isolate busy; it committed.
- **Take SQL that ends the transaction out of a test of `refreshDatabase`** (`COMMIT`; on
  MySQL and MariaDB a `CREATE`, `ALTER`, `DROP` or `TRUNCATE` too). The test fails now; its
  rows stayed for the next ones.
- **Await `validate()` before `validated()`** (`git grep -n "validated()"`). After a run that
  failed it throws the `ValidationException`, and before one has ended a `StateError`; it
  gave the input as it was. `request.validate` and form requests are as before.
- **`restore()`, and writes after `onlyTrashed()`, of a model without `softDeletes`** are a
  `StateError`. They wrote every row that the query matched.
- **A `save()` with another primary key whose row is gone** throws a
  `ModelNotFoundException`; it returned `true`.
- **A `catch` around a query that expects a `QueryException` of your own `DB.listen`
  listener** no longer gets one: what the listener throws comes out as it is.
- **Give a call to a coordinator service of your own the `timeout` that it needs.** With one
  isolate it ends after a second too, as with several; it waited.
- **Give the constructor of a `MailMessage` all recipients and attachments.** Its lists
  cannot be changed any more.
- **Tests with `Http.fake`**: a stub longer than `maxResponseSize()`, or one whose stream does
  not end within the `timeout()`, fails as a real answer does. `expectNoImports()` fails for
  a directory that is not there.
- **Round prices before they reach `Payment.checkout`** (`daravel_payments`), and give a
  shipping cost a line of its own. An amount with more decimals than the currency has, and
  with Stripe `items` that do not add up to the `amount`, are an `ArgumentError`
  ([Payments](payments.md)).
- **Write `{+name}` in the URI template of an MCP resource whose values hold a `/`.** `{name}`
  matches none with a `/` or `\` in it any more, also not as `%2F` or `%5C` ([MCP](mcp.md)).
- **Have the table `cache_locks`** (`CreateCacheTable`, or Laravel's own migration) with
  `MCP_SESSION_STORE=database`, and for `daravel_livekit` with `CACHE_STORE=database`: both take
  a lock now.
- **Run every process that uses the folder of a `file` cache as one user.** A lock or an entry
  that the process may not read or delete is a `FileSystemException`; it was taken for done.

### 1.37: what gives another result, without an error

- **Change scripts with `migrate:rollback --step=N`** (`git grep -n "rollback.*--step"`, and in
  your CI). `N` counts migrations, as in Laravel. Without `--step` it is still the last batch;
  run it once for each batch that you mean.
- **Look at the order of `throttle`, `auth` and `can`** (`dartisan route:list` shows the one that
  runs). They run in the order of Laravel's `$middlewarePriority`, however the route writes them.
  A guest gets the `401` before a `throttle` counts, so a limit that is to count guests needs a
  route without `auth`; and what a policy refuses counts against the limit. A middleware of
  your own written between `throttle` and `auth` runs after `auth` now: write it before both
  where it sets up what finds the user (the tenant, say). `m.priority([...])` keeps an order of
  your own; what it names runs before all others, so begin with `EncryptCookiesMiddleware` and
  `StartSessionMiddleware` where the route has a session ([Routing](routing.md)).
- **Ask `dartisan route:explain GET /items/42` where two routes can answer one path.** What the
  parameters are called no longer decides: fixed text goes before a parameter, then the route
  registered first, and of several with `where('page', '.+')` the one with more behind it.
- **From before 1.36.2: give limits of one limiter a key of their own with `by`** when you clear them with
  `RateLimiter.clear`, or return one only sometimes. Limits with the same key count apart, as in
  Laravel; the running counters start again.
- **Leave out a second `withEvents`, `withSchedule`, `withRateLimits` or `withJobs`** where it was
  there to replace the first (`git grep -nE "\.with(Events|Schedule|RateLimits|Jobs)\("`). All of
  them count, so the same listeners given twice run twice.
- **Repeat the `.unique().change()`, `.index().change()` and `table.primary([...])` of old migrations**
  in a new one (`git grep -nE "(unique|index|primary)\(\)\.change\(|\.primary\(\["`). They made no key
  on most databases, without a word, and a migration that has run is not run again.
  `dartisan schema:diff` names the keys that a database lacks. On a new database the old migration
  makes them now, so look first whether there is a primary key ([Database](database.md)).
- **Correct the rows that a `Cast.dateTimeIn(zone)` wrote with an offset in the `dateFormat`**
  (`P`, `O`, `T`, `e`, `U`, `c`), once, before new ones are written: they are off by the offset of
  the zone (`git grep -n "dateTimeIn("`). Stop every process of 1.36 first, since it goes on
  writing them so, and nothing tells a corrected row from another. The changelog says how.
- **Look for rows without a parent where a relation's query made them**
  (`git grep -n "relatedQuery"`): `create`, `firstOrCreate` and the others left the foreign key
  `NULL`. They set it now, over what the attributes say.
- **`chunk()`, `chunkById()` and `lazy()` keep to the `limit()` and `offset()` of their query.** A
  limit that had no effect ends the walk there now. And `whereAny([], ...)` matches no row; it was
  left out.
- **Give `Http` a `when:` where a `POST` may be asked twice** (`git grep -n "retry("`). Without one a
  `POST` or `PATCH` is not sent again when the connection fails after the status and all headers
  of its answer have come. `asForm()` sends `1` and `0` for a
  boolean, and nothing for `null`.
- **A job of the `sync` queue with `retryUntil` fails at its first exception**, with a record in
  `failed_jobs`; it was lost.
- **Prune expired tokens with the guard that lets them live longest**
  (`git grep -n "pruneExpired"`) where two guards share the users and the table. `pruneExpired()`
  also deletes what is past the lifetime of its guard (`AUTH_TOKEN_EXPIRATION`), so the first
  run can delete many rows, those of Laravel too.
- **Set `HTTP_SEND_TIMEOUT` higher where clients stop reading for longer than five minutes** (a paused
  download, a player), or to `0`. On Linux the server disconnects them; it waited for ever.
- **Set `DB_TERMINATE_ORPHANED_SESSIONS=false` behind a pooler** (ProxySQL, MaxScale, PgBouncer in
  transaction mode) also for a server with one isolate and embedded workers.
- **MySQL and MariaDB: set the zone with `DB_TIMEZONE`**, not with a `SET time_zone` outside
  `DB.transaction`: that one has no effect on later queries.
- **Ask in the assertion of `Mail.fake()` who got a mail**:
  `assertSent<WelcomeMail>((m) => m.hasTo('ana@example.com'))`. The recipients of `Mail.to(...)`
  are no longer added to the mailable itself.
- **A task with `onOneServer()` keeps its lock for 23 hours**; it was one, as in Laravel. One that
  runs each minute has up to 1,380 of them in the lock store.
- **Drop a `notifications`, `sessions`, `activity_log` or `media` table with rows yourself** when a
  rollback is to take it away: `migrate:rollback` leaves it, and prints the statement.
- **`App.locale`, not `request.attributes['locale']`**, has the locale of `SetLocaleMiddleware`
  (`git grep -n "attributes\['locale'\]"`).
- **From before 1.36.2, `daravel_payments`: look for payments in UGX, BHD, JOD, KWD, OMR and TND.** Stripe took a
  hundredth or a tenth of the amount, and the order was marked paid. A checkout of these that was
  begun before the upgrade and is paid after it is an `amountMismatch`.
- **`daravel_session`: keep the name of the cookie with `SESSION_COOKIE`** where `APP_NAME` has an
  accent or a sign such as `'` or `.`; without it the visitors log in once more. And look through
  the patterns of `csrfExcept`: a `*` in the middle works now.
- **`dartisan schema:diff` can exit 1 for a database that it passed**: it compares keys, indexes,
  foreign keys and checks too.

### 1.37: new names

- **`listDirectory`, `SafeDirectories`, `PhpEnum`, `PrioritizedMiddleware`, `MiddlewarePriority` and
  `RunsAfterBindings`** are new in `package:daravel`, `diagnosisLine` in its `database_driver.dart`,
  and `ProfileCommand` in `package:dartisan_cli`. Rename yours, or hide the package's name in the
  import, where `dart analyze` reports a clash.

### Back to 1.36

Your code goes back together with the packages: `truncate(cascade: true)`, `listDirectory` and the
other new names do not compile with 1.36.

- **On the server**, point `current` at the previous release and restart the server, the workers and
  the scheduler ([Deployment](deployment.md#vps-with-systemd-and-caddy)), not with a swap: the
  supervisor would stay the one of 1.37. With `CACHE_STORE=file`, stop all processes first.
- **In `.env`** nothing has to go: 1.36 passes over `HTTP_SEND_TIMEOUT` and
  `PULSE_WORK_QUERY_THRESHOLD`.
- **In the project**, put back the revision from before the upgrade, with its `pubspec.yaml` and
  `pubspec.lock`, and run `dart pub get --enforce-lockfile`. A bundle built with 1.37 must not be
  deployed any more: build again.
- **In scripts**, `migrate:rollback --step=N` counts batches again.

1.37 has no migration of its own, so there is none to roll back. Servers and workers of both versions
can run side by side on one database and one Redis while you change over, and while you go back.

## Upgrading to 1.36

This part is for an application that runs on Daravel 1.35.x, whether it stops at
1.36 or goes on to a later one. It names every breaking change of 1.36. Each item
begins with what to do or what is so now, and concerns you only when you use what it
names. 1.36 requires Dart 3.14 or later, as 1.35 does. An application still on 1.34
does [Upgrading to 1.35](#upgrading-to-135) below first.

The steps are [those above](#the-steps). To stop at 1.36, name
`">=1.36.0 <1.37.0"` for every Daravel package by hand and run `dart pub upgrade`:
`^1.36.0` takes the later ones too. 1.36 has no migration of its own, and no setting
that you must change.

Restart the server with the first deploy, and do not swap it: a supervisor of 1.35
cannot tell `bin/server serve:swap` how the swap ended. From the next deploy on you can
use that command, once `bin/server.dart` hands its arguments on
(`Application.serveWith(createApp, arguments: args)`)
([Deployment](deployment.md#waiting-for-the-outcome)).

Look at two things first. No compiler and no start reports them, and a test only
when it runs through the place:

- **`async` closures that build a query.** They are refused now. Until now a
  condition after their first `await` was missing from the query
  ([below](#136-what-fails-while-it-runs)).
- **A `Gate.after` hook that returns `true`.** It no longer opens what a policy
  refused, so its users get a `403` ([below](#136-what-fails-while-it-runs)).

### 1.36: what can stop the start

- **Give a `switch` over all kinds of `Cast`, or over `SchemaDifferenceKind` of
  `dartisan_cli`, a case for the new one**: `EncryptedCast()`, or
  `SchemaDifferenceKind.onUpdate`
  (`git grep -nwE "JsonCast|missingTable" -- '*.dart'`). Without that or a default it
  no longer compiles; `dart analyze` names it.

### 1.36: what fails while it runs

- **Get a value before the query, not in an `async` closure that builds the query.** A
  closure that builds a query or a table and gives a `Future` is an `ArgumentError`
  before its query runs. It was taken, but nothing waited for it: what it added after
  its first `await` was missing, so a `SELECT` gave rows of others and a `DELETE` took
  too many. Look at what such a place has done until now, too. This holds for the groups
  of `where` and `whereNot`, `when`, `unless`, `tap`, joins, scopes, `whereHas`,
  `withCount` and the other aggregates, eager loads, `Schema.create` and `Schema.table`
  (`migrate` stops there), the `where` of `Rules.unique` and `Rules.exists`, `constrain`
  of `daravel_scout` and `customSorts` of `daravel_teorion`. An `async` closure without
  an `await` is refused too, and so is one that returns the `Future` of a query, such as
  `tap((q) => q.count())`. Closures that are awaited stay as they are: `chunk`,
  `chunkById`, `DB.transaction` ([Database](database.md#nested-conditions)). The search
  knows the usual names of the parameter; add yours:

  ```bash
  git grep -nE "\((q|query|sub|builder|join|t|table|(QueryBuilder|JoinBuilder|Blueprint|ModelQuery<[A-Za-z]+>) [a-z]+)(, *(List<Object\?> )?[a-z_]+)?\) (async|=>.*\.(count|exists|first|get|pluck|update|delete|insert)\()" -- '*.dart'
  ```
- **Move a `Gate.after` hook that allows something to `Gate.before`**
  (`git grep -nE "\.after\(" -- '*.dart'`). One that returns `true` no longer
  opens what a policy, an ability or a `before` hook refused, as in Laravel; what it
  returned replaced every answer. In `before`, return `true` for those it opens for and
  `null` for all others, since a `false` there refuses them everything. An `after` hook
  still allows where nothing else answered (the ability is not defined, or its callback
  or policy method returned `null` or is not written), and still refuses what was
  allowed ([Authorization](auth.md#authorization)).
- **Read the values first where a subquery is on another database**:
  `final ids = await reports.pluck('id')`, then `whereIn('id', ids)`. A subquery made
  for another database is an `ArgumentError`, also the one that `whereHas`, `withCount`
  and the other aggregates make for a model with a `connection` of its own. It read a
  table of that name on the connection of the query, or failed because there is none.
  Look at subqueries and relations with one of the connections that this finds:

  ```bash
  git grep -nE "\bconnection: |ACTIVITY_LOGGER_DB_CONNECTION"
  ```

  Look for `ACTIVITY_LOGGER_DB_CONNECTION` in the `.env` of the server too: with it,
  `whereHasMorph('causer', ...)` of the activity log is such a query. Two connections to
  one server and database are fine; a replica under a host name of its own counts as
  another server, so write the subquery on the connection of the query. In a test, two
  `:memory:` databases are two, and a connection that is not configured is a
  `ConfigException` ([Database](database.md#querying)).
- **Give a model `keyType: .string` if its table holds keys that are no UUID or ULID**,
  and set the keys yourself (`git grep -nE "keyType: .*\.(uuid|ulid)" -- '*.dart'`). A
  route that binds a model by a `.uuid` or `.ulid` key answers `404` for any other value,
  or calls the route's `missing`, without asking the database, as in Laravel. It found
  such a row, for example one that a seeder wrote with the id `admin`.
- **Name `useCurrentOnUpdate()` in the migration where Laravel made the column with it**
  (`git grep -niE "schema:diff|on update current_timestamp"`):
  `table.timestamp('seen_at').useCurrent().useCurrentOnUpdate()`. On MySQL and MariaDB
  `dartisan schema:diff` now reports `on update` for a column that has it in only one of
  the two databases, or with another precision, and ends with 1; it saw no difference. A
  database that Daravel builds without it keeps the old time at an update. A
  `defaultRaw('CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP')` goes on working: use one
  of the two, not both ([Database](database.md#column-modifiers-that-depend-on-the-database)).
- **`daravel_excel`: a damaged workbook can be a `ZipFormatException`**
  (`git grep -nE "Excel\.(import|toArray)\(|XlsxReader" -- '*.dart'`): one with an element
  of an extension that is not closed, or with more than 64 prefixes for its own elements.
  It was read. Catch the exception where a user uploads the file.

### 1.36: what gives another result, without an error

- **Order a table with `.ulid` keys by `created_at` if both spellings are written to
  it.** A new key, that of an access token included, is in lower case, as Laravel's
  `HasUlids` writes it; it was in upper case. Rows with the old ids are found by them as
  before. SQLite, and PostgreSQL with the `C` collation, sort the new ids after the old
  ones, which is their order by age, but not while workers of 1.35 or a Laravel
  application write to the same table. Look also at patterns that take capitals only, in
  the clients too: a route with one answers `404` for every new key. And at code that
  compares with `Str.ulid()`, which stays in upper case ([ORM](orm.md#uuids-and-ulids)):

  ```bash
  git grep -nE "keyType: .*\.ulid|HJKMNP|\[(0-9A-Z|A-Z0-9)\]"
  ```
- **Set a key of your own in a `creating` observer always, not only where there is
  none** (`git grep -nw "creating" -- '*.dart'`). A new model with a `.uuid` or `.ulid`
  key has it there already, as in Laravel; it was `null`, so `post.id ??= ...` no longer
  sets yours.
- **Look at what follows `Gate.any`, `none` and `denies` where a policy or an ability
  throws an `AuthorizationException`, or calls `Gate.authorize` itself**
  (`git grep -nE "AuthorizationException|\.authorize\(" -- '*.dart'`). They say that it is
  denied, as in Laravel, and so do `Gate.allows`, `check` and `inspect`. They let the
  exception through, which ended the request with a `403`; now the request goes on:
  `Gate.any(['update', 'view'])` asks `view` too, and `Gate.none(['banned'])` and
  `Gate.denies('banned')` are `true`. A `catch` around them no longer runs.
  `Gate.authorize` throws as before.
- **Compare with `true` where you call a method of a policy yourself, without the Gate**
  (`git grep -nE "Policy\(\)\." -- '*.dart'`). A method of `Policy` that yours does not
  write returns `null`; it returned `false`. The Gate refuses both.
- **`daravel_excel`: take out the 1,462 days that an import adds itself**
  (`git grep -nE "ExcelDate\.|date1904|1462" -- '*.dart'`). In an import of a workbook that
  counts its days from 1904, an option of Excel for Mac, `ExcelDate.toDateTime` and
  `ExcelDate.fromDateTime` use that system now, as in Laravel Excel. The dates were four
  years and a day early, and stay so in rows that are stored already. Write
  `date1904: false` in two places of such an import: for a date of another workbook that
  it reads with `Excel.toArray` (`date1904: await Excel.date1904(other)` if that one may
  be of either system), and for a number that it makes of a date and gives to an export or
  an `XlsxWriter`, unless you give the `DateTime` itself. An explicit `date1904:` counts as
  before, and jobs that the import dispatches are not changed ([Excel](excel.md)).
- **`daravel_excel`: a cell no longer holds how its text is spoken**, such as the furigana
  of a Japanese name; `XlsxReader` added that to an inline text. So an import that looks
  a row up by such a text does not find the one that an earlier import stored. What Excel
  writes for its extensions is left out too: because of it `XlsxReader.date1904` was as a
  rule `false` for a workbook of the 1904 system from Excel 2013 or later.
- **Add what describes a whole queue worker to `Context` before the worker begins**
  (`git grep -nE "Job(Processing|Processed|Failed)|QueueWorker\(" -- '*.dart'`). What a
  listener of these events adds goes with the job, as in Laravel; it stayed for the next
  jobs and in the log entries of the worker. `schedule:work` does the same each minute for
  the conditions of its tasks. Give each of two `QueueWorker`s that you run yourself a
  scope, `app.run(() => worker.run(...))`: in one scope the end of a job of the one takes
  away what the listeners of the other have added ([Context](background.md#context)).
- **`JwksVerifier`: look at how often your provider lets you fetch its keys**
  (`git grep -nE "JwksVerifier|refetchInterval" -- '*.dart'`). Tokens with a `kid` that is
  not known can bring about 6 fetches a minute for each isolate and application container;
  it was one. A new key of the provider is refused for about 10 seconds at most, no longer
  for up to a minute. With `refetchInterval: const Duration(minutes: 6)` it is one fetch a
  minute again ([JWKS](auth.md#tokens-of-an-identity-provider-rs256-jwks)).
- **`SseStateChannel`: catch the error of a `publish` in the zone that calls it**
  (`git grep -n "SseStateChannel" -- '*.dart'`), so for a `publish` from a listener in the
  zone of the `listen`. That is where the error of one that waited behind another goes; it
  went to the zone of the `publish` that ran before it.
- **`Response.sse`: send an `id` with each event where a client may miss none**, and go on
  from `Last-Event-ID` when it comes back (`git grep -nE "Response\.sse\(" -- '*.dart'`). A
  client that is cut off for being slow gets the rest of the event it is taking and then
  `retry: 1000`; the events that waited behind that one are dropped, where it still got
  them when it read on ([Responses](responses.md#server-sent-events-and-websockets)).
- **With `APP_PROCESSES` above 1, link one `storage/` into every release**
  (`git grep -n "APP_PROCESSES"`, and in the settings of the server). The server now keeps
  `server-<port>.json` and `server-<port>.lock` in `storage/framework`, for `serve:swap`
  and `doctor --live`; one that cannot write them runs as before, with a warning in the
  log. The embedded queue and scheduler (`SERVER_EMBED_*`) of a release that a swap starts
  begin once it has taken over; they began beside those of the release that served
  ([Deployment](deployment.md#waiting-for-the-outcome)).
- **Take the `MALLOC_` settings out of the unit or the container** (`git grep -n "MALLOC_"`,
  and on the server), if you have them from an earlier version of this guide. On Linux with
  glibc the server, `queue:work`, `schedule:work` and `horizon` now give the memory of
  large uploads and downloads back by themselves; without the settings they kept it. What
  the environment sets still counts, and `MEMORY_GIVE_BACK=false` leaves glibc as it is
  ([Deployment](deployment.md#vps-with-systemd-and-caddy)).

### 1.36: new names

- **`Subquery`, `EncryptedCast` and `StringEncrypter`** are new in `package:daravel`, and
  `ServeSwapCommand` in `package:dartisan_cli`. Rename yours, or hide the package's name in
  the import, where `dart analyze` reports a clash.
- **An `extension` of your own that added what a class has now gives way to it**, and
  nothing reports that: `useCurrentOnUpdate()`, `charset()` and `collation()` of a column,
  `charset()` and `collation()` of a table, or `encryptStringSync()` of the `Encrypter`.
  Delete yours
  (`git grep -nE "extension (.* )?on (ColumnDefinition|Blueprint|Encrypter)" -- '*.dart'`).

### Back to 1.35

Your code goes back together with the packages, since code that uses something new, such
as `Cast.encrypted`, `uniqueIds` or `useCurrentOnUpdate()`, does not compile with 1.35,
and `ExcelDate` without `date1904: true` reads an import of the 1904 system there as one
of 1900 again.

- **On the server**, point `current` at the previous release and restart the server, the
  workers and the scheduler ([Deployment](deployment.md#vps-with-systemd-and-caddy)). Do
  not swap to it, neither with `serve:swap` nor with the deploy script that goes back by a
  swap: the supervisor would stay the one of 1.36, and the `bin/server` of 1.35 does not
  know `serve:swap`.
- **In the unit file**, put `ExecReload=/bin/kill -HUP $MAINPID` back where you swap
  with `APP_PROCESSES` above 1. Take `ExecReload` out for a server of one process, which a
  `SIGHUP` stops in 1.35. Put the `MALLOC_` settings back if you had them. Then run
  `sudo systemctl daemon-reload` before the restart.
- **In `.env`** nothing has to go: 1.35 passes over `SERVER_SWAP`,
  `SHUTDOWN_REPORT_FORCED` and `MEMORY_GIVE_BACK`. It runs a server with `SERVER_SWAP=true`
  as one process on `APP_PORT`, so the proxy must still list that port.
- **In the project**, put back the revision from before the upgrade, with its
  `pubspec.yaml` and `pubspec.lock`, and run `dart pub get --enforce-lockfile`. A
  bundle built with 1.36 must not be deployed any more: build again.

1.36 has no migration of its own, so there is none to roll back. Servers and workers of
both versions can run side by side on one database and one Redis while you change over,
and while you go back. Know what they do not share:

- **Columns with `Cast.encrypted` or `Cast.encryptedJson`.** 1.35 has no such cast. A model
  there gives the encrypted text as it is stored, and writes plain text, which 1.36 then
  cannot decrypt (`DecryptException` when the attribute is read). Begin to use the casts
  once every process runs 1.36. After the way back, read such a column with
  `await Crypt.decryptString(...)` and write it with `await Crypt.encryptString(...)`, which
  1.35 has.
- **Columns of `uniqueIds`.** 1.35 does not fill them. An insert fails where the column
  must not be null: set the id in a `creating` observer there.
- **ULID keys.** 1.35 writes them in upper case again and finds those in lower case. On
  SQLite, and on PostgreSQL with the `C` collation, its new rows then sort before those of
  1.36: order by `created_at`.
- **`storage/framework/server-<port>.json`.** 1.35 neither writes nor reads it. A file or a
  `.lock` that 1.36 left there does no harm.

## Upgrading to 1.35

This part is for an application that runs on Daravel 1.34.x, whether it stops at
1.35 or goes on to a later one. It names every breaking change of 1.35. Each item
begins with what to do or what is so now, and concerns you only when you use what it
names. 1.35 requires Dart 3.14 or later, as 1.34 does. An application still on 1.33
does [Upgrading to 1.34](#upgrading-to-134) below first.

The steps are [those above](#the-steps). To stop at 1.35, name
`">=1.35.0 <1.36.0"` for every Daravel package by hand and run `dart pub upgrade`:
`^1.35.0` takes the later ones too. 1.35 has no migration of its own, and no setting
that you must change.

Look at two things first. No compiler, test or start reports them:

- **Clients that join a base URL and a path.** `https://api.example.com/` and
  `/posts` make `//posts`, which is a `404` now
  ([below](#135-what-fails-while-it-runs)).
- **`TINYINT(1)` and `BIT` columns on MySQL and MariaDB.** They read as the number
  they hold ([below](#135-what-gives-another-result-without-an-error)).

### 1.35: what can stop the start

- **Take a whole segment of a path as one parameter.** A route with a parameter
  beside fixed text or another parameter, such as `/files/{name}.{ext}` or
  `/@{user}`, is an `ArgumentError` when it is registered. It was registered before,
  but `routeParams['name']` was never there. Write `/files/{file}` with
  `where('file', ...)`, and divide the value in the handler. The error names the
  path; all of them at once:

  ```bash
  git grep -nE "[A-Za-z0-9@._~-]\{[A-Za-z0-9_]+[?*]?\}|/\{[A-Za-z0-9_:]+[?*]?\}[A-Za-z0-9@._~{-]|/:[A-Za-z0-9_]+[.:]" -- '*.dart'
  ```
- **Give a form request to the typed route itself**
  (`git grep -nE "\.validates\(|(post|put|patch|delete)Validated\(" -- '*.dart'`).
  A `postValidated`, `putValidated`, `patchValidated` or `deleteValidated` with
  another form request in `.validates(...)` is a `StateError` when it is registered.
  The one in `.validates` took the place of the route's own before, whose
  `authorize()` was then not asked.
- **Rename a member `embed` of a `Mailable`** (`git grep -nw "embed" -- '*.dart'`).
  `Mailable` has a method of that name now, which puts an image into the message
  ([Mail](mail.md)), so one with another signature no longer compiles.
- **MariaDB: a new `foreignUuid()` to an old id needs a `CHAR(36)`**
  (`git grep -n "foreignUuid(" -- '*.dart'`). With the `mariadb` driver on 10.7 or
  newer, `uuid()`, `foreignUuid()` and `uuidMorphs()` make a `UUID` column, no longer
  `CHAR(36)`, and MariaDB ties columns of one type only: the migration fails. For an
  id that was made before 1.35 write:

  ```dart
  table.char('user_id', length: 36);
  table.foreign(['user_id']).references('id').on('users');
  ```

  Where all migrations run again, as for a test database, all of these columns are
  `UUID`. Such a column refuses a text that is no UUID, and gives one in capitals back
  in small letters ([Database](database.md#types-that-depend-on-the-database)).
- **`arguments: args` for `serveWith` is yours to add.** With it, a compiled server
  that is given arguments says so and ends with 64; without it, it ignores them as
  before. Look first at what starts the server: a unit file or a container that
  passes an argument then no longer starts it.

### 1.35: what fails while it runs

- **Leave out one slash where a client joins a base URL and a path.** A path with an
  empty segment before its end (`//posts`, `/api//posts`) is a `404`, as in Laravel;
  it reached the route of `/posts`. Only a route that takes the rest of a path
  (`{path*}`, or a constraint such as `.*`) still answers it. Slashes at the end make
  no difference, as before. In the code and the settings of each client, look for a
  base URL that ends with a slash, and in the access log for `//`:

  ```bash
  git grep -nE 'https?://[A-Za-z0-9.:_/-]+/([^A-Za-z0-9.:_/{#?%$-]|$)'
  ```
- **Resolve `.` and `..` before you send a path.** A path with such a segment, also
  written `%2e`, is a `400`, on every engine. Browsers and most HTTP clients resolve
  them already ([Routing](routing.md)).
- **End the lines of a chunked body with CRLF.** A client that writes its chunks by
  hand with LF gets its connection closed on `dart:io` too, as on the native engines.
- **Name a method that the route has in `_method` and `X-HTTP-Method-Override`**
  (`git grep -niE "_method|x-http-method-override"`, in the clients too). A word that
  no route has (`FOO`) is a `405`, and what is no word (`P-T`) a `400`; the `POST`
  route ran. An empty value, `GET`, `HEAD`, `OPTIONS`, `CONNECT` and `TRACE` are still
  ignored.
- **Check the parameters of `integer`, `numeric`, `alpha`, `alpha_num`, `alpha_dash`,
  `url` and `uuid`: they count now.** They were ignored. `url:https` refuses
  `http://…`, `integer:strict` refuses the `'5'` of a form or a query, `alpha:ascii`
  refuses `é`, and `url:ftp` takes `ftp` and no longer `http`. `dartisan lint` reports a
  parameter that the rule does not know (`uuid:v4`)
  ([Validation](validation.md)). To find them:

  ```bash
  git grep -nE "[^A-Za-z_](integer|numeric|alpha|alpha_num|alpha_dash|url|uuid):[A-Za-z0-9]" -- '*.dart'
  ```
- **Double quotes around a parameter of a rule are no part of it any more**
  (`git grep -nE '[a-z_]:([^ ]*,)?[!-#]' -- '*.dart'`). `in:"a"` takes `a`, where it took
  `"a"`. So a parameter can hold a comma: `in:"red, dark",blue`. A quote that belongs to
  the value is written twice: `in:"6"" pipe"` takes `6" pipe`.
- **A backslash before a dot in a rule key makes the dot part of the key**
  (`git grep -nE "[A-Za-z_*][\\]\.[A-Za-z_*]" -- '*.dart'`, which shows regular
  expressions too). `r'a\.b'` is the key `a.b` of the input itself; it was the key `b`
  below a key `a\`. The same holds for a field that a rule names.
- **Read a `list<T>()` of the validated data as the type its rules guarantee**
  (`git grep -n "\.list<" -- '*.dart'`). It converts all items at once, so
  `list<int>('ids')` works for a form, and an item that is no `T` is a `StateError` at
  the call. It failed only where the item was used. The list is a new one: what you
  write into it no longer shows up in the validated data.
- **MySQL and MariaDB: raise `DB_QUERY_TIMEOUT` where a `COMMIT` can take longer**
  than that and five seconds, behind a backup that holds
  `FLUSH TABLES WITH READ LOCK` for example. It is an
  [`UnknownCommitException`](database.md#when-nobody-knows-whether-it-committed) then,
  and its connection is closed; it was waited for as long as it took.
- **MySQL and MariaDB: a `SELECT` in a transaction loses its connection after the same
  time**, and the transaction with it, as one outside a transaction does. The server
  stops most of them earlier. It does not where you have set a longer
  `max_execution_time` or `max_statement_time` outside the transaction, as in
  `onConnectionOpen` (`git grep -niE "max_(execution|statement)_time"`), nor, on MySQL,
  for a stored function that writes. Raise `DB_QUERY_TIMEOUT` there, or give the
  statement a hint: `/*+ MAX_EXECUTION_TIME(600000) */`
  ([Database](database.md#statement-timeouts-on-mysql-and-mariadb)).
- **MariaDB: a statement that the server stopped at `DB_QUERY_TIMEOUT` is a
  `StatementTimeoutException` also where MariaDB gives no error.** After a standstill of
  the server some of them were answered as if they had found nothing: no rows, a count
  of 0, no row changed.
- **`daravel_permission`: give every model an alias under `Relation.enforceMorphMap`**
  (`git grep -n "enforceMorphMap(" -- '*.dart'`). Giving a role or a permission to a
  model without one throws, as in Laravel; its class was stored.
- **`daravel_permission`: a whole number is the id of a permission**
  (`git grep -nE "(givePermissionTo|revokePermissionTo|syncPermissions)\(" -- '*.dart'`).
  In these three it was read as the name of one. A text of digits is still a name.
- **`daravel_payments`: catch `ServiceUnavailableHttpException` around your own call of
  `handleWebhook`** (`git grep -n "handleWebhook(" -- '*.dart'`). It is what a gateway
  without all its keys throws, with the `ConfigException` as its `cause`; that one was
  thrown itself. The gateway gets a `503`, no longer a `500`.

### 1.35: what gives another result, without an error

- **Check each route whose constraint allows a slash** (`.*`, `.+`, `[^.]+`, `\S+`, a
  router-wide `pattern`, a `whereIn` of values with a slash). Its parameter takes
  several segments, as in Laravel, so the route answers deeper paths, and `/{any}` also
  `/`, which no route answered: a `404`, or a `405` for the path of a `POST` route, or
  what went to the fallback route or to `withUpstream`. What another route or a file of
  `withStatic` answered stays with it. To keep one segment write `[^/]+`. The search
  shows queries on such texts too:

  ```bash
  git grep -nE "(where|pattern)\('[A-Za-z0-9_]+', *r?'.*([.][*+]|\[\^|[\\][SDW]|/)" -- '*.dart'
  ```
- **Let a client that wants JSON name it first in `Accept`**
  (`git grep -niE "accept.{0,6}:.*,.*json"`, in the clients too). With
  `Accept: text/html, application/json` it gets what a browser gets: a redirect for a
  guest or an invalid form, an HTML error page in debug mode. JSON anywhere in the
  header was enough. The type with the highest `q` counts, and of several the first.
  A client that sends only `application/json` sees no change.
- **Compare a boolean with `data.boolean('flag')`, not as text**
  (`git grep -nE "[!=]= *'(true|false)'" -- '*.dart'`). `string` and `maybeString` of
  the validated data give `'1'` for true and `''` for false, as PHP does, and `'10'` for
  a JSON `10.0`. They gave `'true'`, `'false'` and `'10.0'`.
- **`request.integer('flag')` and `request.float('flag')` give 1 or 0 for a boolean**,
  as in Laravel. They gave the fallback.
- **Add `required` to the other field where it has to be there.** With `date_format`
  on a field, `before:other`, `after:other` and their kind pass while `other` is
  missing or `null`, as in Laravel; they failed. To find them:

  ```bash
  git grep -nE "date_format:[^']*(before|after)|(before|after)[^']*date_format:" -- '*.dart'
  ```
- **Write `uuid:4` where an id of that version is meant**
  (`git grep -nwE "uuid" -- '*.dart'`). `uuid` alone lets the nil UUID and old GUIDs
  through too, as in Laravel; it took only the versions 1 to 8.
- **`in` takes a boolean and a number by the text that PHP gives them**: `in:1,0` takes
  `true`, and `in:1` a JSON `1.0`. They were refused. It refuses nothing that it took.
- **An empty key counts in the path of a value.** `distinct` compares the values below
  one too, where it passed them. An `except` of `TrimStringsMiddleware`, or an input
  transformer of your own, sees the whole path: `.password`, not `password`, for
  `{"": {"password": …}}`.
- **MySQL and MariaDB: give a `TINYINT(1)` that you compare with 1 the `boolean` cast**,
  if it can hold other numbers than 0 and 1. The cast is true for any number but 0. Such
  a column reads as the number it holds, as in Laravel. Every number above 0 was
  read as 1, and one below as 0, so a status of 2 was a 1 in queries, in models and in
  their JSON. The columns:

  ```sql
  SELECT table_name, column_name, column_type FROM information_schema.columns
  WHERE table_schema = DATABASE()
    AND (data_type = 'bit' OR column_type LIKE 'tinyint(1)%');
  ```

  The comparisons with 0 or 1, and what reads the first byte of a `BIT` (next item):

  ```bash
  git grep -nE "\['[A-Za-z_]+'\](\[0\]| *[!=]= *[01]\b)" -- '*.dart'
  ```
- **MySQL and MariaDB: read a `BIT` as a number**, `row['flags']` in place of
  `row['flags'][0]`. It was a list of bytes. Above 2^63 - 1 it is a `BigInt`. Run
  `dartisan model:sync` again for a model with such a column: its accessor is an `int`
  now. A write still takes bytes. A few expressions over a `BIT` need a `+ 0`
  ([Database](database.md)).
- **MySQL and MariaDB: a `DATETIME`, `TIMESTAMP` or `TIME` has as many digits of the
  second as its column**, as in Laravel: `2026-02-28 13:14:15.120` of a `DATETIME(3)`.
  A query with a binding gave six, or none where they were zero. Look at code and
  clients that compare or cut this text.
- **MySQL and MariaDB: bind `'$number'` where a `BigInt` is meant as text**
  (`git grep -nw "BigInt" -- '*.dart'`). It is sent as a number when a `BIGINT` holds
  it; it was sent as text. Text is meant when you compare it with a column of text or a
  JSON path, store it as a text under a JSON path, or name a member of an `ENUM` or
  `SET`. Without an error, these find or store something else. A whole JSON column and
  `JSON_CONTAINS` on MySQL refuse a number ([Database](database.md)).
- **PostgreSQL: use `whereLike()` or `'ilike'` to search a `citext` without its case**
  (`git grep -n ", *'like'," -- '*.dart'`). `where(column, 'like', ...)` compares the
  text of the column, as in Laravel, so with its case; a `char(n)` is compared without
  the spaces that fill it. `text` and `varchar` are as before.
- **Migrations: a new `float()` is a double, a new `uuid()` on MariaDB a `UUID`**
  (`git grep -nE "\.(float|uuid|foreignUuid|uuidMorphs|nullableUuidMorphs)\(" -- '*.dart'`).
  Tables that exist keep their types, and `dartisan schema:diff` reports the difference.
  Either change the column in a new migration, `table.float('ratio').change()`, or write
  the old one as the table is: `table.float('ratio', precision: 24)`,
  `table.char('id', length: 36)`.
- **Migrations on MySQL and MariaDB: write each backslash of a default or of an
  enumeration value once** (`git grep -nE "(defaultTo|enumeration)\(.*[\\][\\]" -- '*.dart'`;
  in a text without `r`, `\\` is one). Two become two when the migration runs again, for
  a new database; one was lost. On a connection whose `modes` has
  `NO_BACKSLASH_ESCAPES`, give the default with `defaultRaw()`. An existing table keeps
  its default: `t.string('type').defaultTo(r'App\Models\User').change()` mends one that
  lost its backslashes.
- **Count through `DB.table('posts')` where `updated_at` must stay**
  (`git grep -nE "\.(increment|decrement)\(" -- '*.dart'`).
  `Post.query().increment('views')` and `decrement` move `updated_at` of the rows, as in
  Laravel, and with it a list ordered by it, a cache key or an ETag. `DB.table` knows
  none of the scopes of the model: give their conditions yourself. A `bulkWriteGuards`
  guard sees `updated_at` among the `values`. Give the model of a table without the
  column `timestamps: false`.
- **Make a row with `create({...})`, not with `update({...})` of a new model**
  (`git grep -nE "newInstance\(|ModelNotFoundException" -- '*.dart'`). `update()` and
  `updateQuietly()` of a model that was never saved, or is deleted, write nothing and
  give `false`; they inserted it. `refresh()` of such a model gives it back, where it
  threw a `ModelNotFoundException`: ask `model.exists`.
- **`forceDelete()` fires `deleting` and `deleted` too**, between `forceDeleting` and
  `forceDeleted`, as in Laravel (`git grep -nE "forceDelet(ing|ed|e\()" -- '*.dart'`).
  An observer that does the same work in both does it twice: keep it in `deleting`, or
  ask `model.isForceDeleting` there. One of a model without soft deletes hears only
  `deleting` and `deleted`, so move there what listens to the other two. A `deleted`
  that saves the model writes the row anew: ask `model.exists` first.
- **Upgrade `daravel_activitylog` and `daravel_medialibrary` together with `daravel`.**
  Beside 1.35, the first of 1.34 writes two `deleted` activities for one
  `forceDelete()`, and the second deletes the media before a `deleting` observer can
  cancel it. In a list of `observers`, put one whose `deleting` can cancel before
  `MediaObserver` (`git grep -n "MediaObserver" -- '*.dart'`): asked after it, it keeps a
  row whose media are gone.
- **`sync`, `syncWithoutDetaching` and `toggle` take the text `'1'` for the id 1**
  (`git grep -nE "\.(sync|syncWithoutDetaching|toggle)\(" -- '*.dart'`), as in Laravel.
  `toggle(['1'])` detaches a row that is there, and `sync(['1'])` leaves it alone; they
  wrote a second one, or a new one in its place. `attached` has numbers then.
- **A pivot's `created_at` and `updated_at` are ISO-8601 dates in JSON**,
  `2026-01-02T03:04:05.000000Z`; they were the text of the column
  (`git grep -niw "pivot"`, in the clients). `model.pivot` in Dart is as before. Those
  that you give to `attach()` are written as given, where a relation with
  `withTimestamps` wrote the time of the call.
- **`ResourceWrapping.wrap('items')` names the rows of a page too**
  (`git grep -n "ResourceWrapping" -- '*.dart'`): `{items, links, meta}`, as in Laravel.
  They stayed under `data`, so let the clients read them under the new key, and write a
  Flutter client again with `dartisan client:flutter`.
- **After `ResourceWrapping.disable()`, read a resource with `additional` or `withMeta`
  data under `data`** (`git grep -nE "additional\(|withMeta\(" -- '*.dart'`). It answers
  `{"data": {"id": 1}, "version": 1}`, as in Laravel, where it answered
  `{"id": 1, "version": 1}`. For the OpenAPI document give such a route the schema of
  the whole body, with `shape: .raw`.
- **Put the entry of a resource before the merge that has the same key**
  (`git grep -nE "merge(When)?\(|whenLoaded\(" -- '*.dart'`). Of a key that is there
  twice the first value stays, as in Laravel; it was the last one. The function of
  `whenLoaded` no longer runs for a loaded relation that is null: the entry is null.
- **With another wrapper than `data`, tell the OpenAPI document which routes do not
  follow it**: `contentType: 'application/vnd.api+json'` in `returns` for a
  `JsonApiResource`, `raw: true` for a paginator without a resource
  ([Routing](routing.md#declared-validation-and-responses)). It names the wrapper for
  them too until then. Accept what `dartisan api:breaking` then says of a route with
  `raw: true`, and of one whose item has a member of the wrapper's name: their document
  changed, not their answer.
- **The OpenAPI document has the values of `in` in the type of the field**: `[1, 2]` for
  `integer|in:1,2`. It had the texts `["1", "2"]`. Look at what reads the document, such as
  a client that another tool generates.
- **A Flutter client that is generated again can have other types**: `List<int?>` and
  `Future<User?>` where the metadata says that an element or an answer may be `null`,
  and `Tag2` for a second object of the title `Tag`. Handle the `null`, or name the
  class; `dart analyze` shows where. The answers of the API are the same.
- **Such a client sends a boolean in a query as `1` or `0`**, no longer as `true` or
  `false`. The `boolean` rule and `request.boolean` read both. Change a handler that
  compares the text, `request.query['active'] == 'true'` (the search for `'true'` above
  finds it).
- **`daravel_permission`: look at the rows under an alias before you deploy**, if the
  application has a morph map (`git grep -nE "[mM]orphMap\(" -- '*.dart'`) and shares its
  tables with Laravel. The roles and permissions that Laravel gave under the alias had
  no effect in Daravel, and have one now. New rows carry the alias; those under the
  class still count ([Permissions](permissions.md#sharing-roles-with-a-laravel-app)).

  ```sql
  SELECT model_type, COUNT(*) FROM model_has_roles GROUP BY model_type;
  SELECT model_type, COUNT(*) FROM model_has_permissions GROUP BY model_type;
  ```
- **`daravel_excel`: a control character stays in an XLSX export**, written as Excel
  writes it (`_x0001_`); it was left out. An import reads `_x005F_x0001_` as the text
  `_x0001_`, as Excel means it. PhpSpreadsheet does not know `_x005F_`.
- **`CACHE_LIMITER=file`: open windows of rate limits start over once**, at the
  upgrade. While old and new processes run beside each other, each version counts for
  itself.
- **`REVERB_SCALING_ENABLED`: each worker isolate reads the members of its presence
  channels every 30 seconds** and sends its clients what they missed. Set another time
  with `REVERB_SCALING_RECONCILE`, or `0` for never
  ([Broadcasting](broadcasting.md#several-servers)).
- **Join a channel before you send a client event on it** (`whisper` of Echo). A client
  that has not joined gets `pusher:error` with the code `4009`; the event was dropped
  without a word.
- **`daravel_mcp`: a client that reads the code of an error finds `-32022`** for an
  `MCP-Protocol-Version` the server does not know, with the known ones in
  `data.supported`. It was `-32000`; the status is still `400`. A `GET` or `DELETE` with
  such a header is a `405`.
- **On Linux, `SIGHUP` stops a server as `SIGTERM` does**
  (`git grep -niE "sighup|kill.* -(1|hup)\b"`, in scripts and unit files). It ended the
  process at once, and had no effect on a server that is process 1 of a container. Under
  `nohup` the server goes on, and with `APP_PROCESSES` above 1 the signal is still the
  swap.
- **A stop in which a worker isolate crashed ends with exit code 1**, and so does one in
  which a process of `APP_PROCESSES` ended with an error of its own. It was 0. Look at
  what reads the exit code, such as systemd or a deploy script.
- **`LOG_CHANNEL`, `LOG_STACK` and `Log.channel` know every channel name of Laravel**
  (`git grep -n "Log\.channel(" -- '*.dart'`). `single` and the others threw a
  `ConfigException`. One that you registered under such a name still wins. Daravel has no
  `slack`, `papertrail` or `syslog`: a warning at boot says what becomes of their lines
  ([Configuration](configuration.md)).

### 1.35: new names

- **`AdvisingHealthCheck` and `ReconnectingRelay`** are new in `package:daravel`. Rename
  yours, or hide the package's name in the import, where `dart analyze` reports a clash.
- **An `extension` of your own that added what a class has now gives way to it**, and
  nothing reports that: `Request.wantsJson`, `Model.isForceDeleting`, or a frequency of
  the scheduler such as `everyThreeMinutes()`. Delete yours
  (`git grep -nE "extension (.* )?on (Request|Model|ScheduledTask|HasManyThrough)" -- '*.dart'`).
- **A `ChannelState` of your own with a relay is asked for `members`**
  (`git grep -nE "implements .*(ChannelState|BroadcastRelay)" -- '*.dart'`):
  `{'channels': [...]}`, answered by channel with
  `{'members': {userId: userInfo}, 'silent': [userId, ...]}`, or with null when it cannot
  tell now. One that refuses it is named once in the log, and its clients are told what
  they were told before. A relay whose connection can be lost implements
  `ReconnectingRelay`.

### Back to 1.34

Your code goes back together with the packages, since code that uses something new,
such as `model.isForceDeleting` or `float(precision:)`, does not compile with 1.34, and
some of what this part asks for means something else there: `givePermissionTo(3)` is a
name again, and the parameters of `uuid:4` are ignored.

- **On the server**, point `current` at the previous release and restart the
  server, the workers and the scheduler ([Deployment](deployment.md#vps-with-systemd-and-caddy)).
- **In the project**, put back the revision from before the upgrade, with its
  `pubspec.yaml` and `pubspec.lock`, and run `dart pub get --enforce-lockfile`. A
  bundle built with 1.35 must not be deployed any more: build again.
- **In `.env`**, take out the channel names that 1.34 does not know from `LOG_CHANNEL`
  and `LOG_STACK`: `single`, `stderr`, `errorlog`, `emergency`, `slack`, `papertrail`,
  `syslog`. 1.34 does not start with one of them.

1.35 has no migration of its own, so there is none to roll back. Servers and workers of
both versions can run side by side on one database and one Redis while you change over,
and while you go back; presence channels too. Know what they do not share:

- **`daravel_permission` with a morph map.** 1.34 does not see the roles and permissions
  that 1.35 stored under an alias, nor does it take them away. Give and take them only
  once every process runs the same version. After the way back, and where no Laravel
  application shares the tables, put the class into those rows, in
  `model_has_permissions` too:

  ```sql
  UPDATE model_has_roles SET model_type = 'App\\Models\\User' WHERE model_type = 'user';
  ```

  That is for MySQL and MariaDB; on PostgreSQL and SQLite write each backslash once.
- **`CACHE_LIMITER=file`.** Each version counts the attempts for itself, so a limit can
  let twice as many through, and starts over once on the way back.
- **Tables that 1.35 made on MariaDB with `uuid()`** keep their `UUID` columns. 1.34
  makes a `CHAR(36)` for `foreignUuid()`, which MariaDB does not tie to them: do not run
  such a migration with 1.34.
- **Numbers on MySQL and MariaDB.** A `TINYINT(1)` that holds a 2 is a 1 again in the
  answers of 1.34, and a `BIT` a list of bytes.
- **Queued mail with an image from `embed()`.** A worker of 1.34 sends the image as an
  attachment, and the message does not show it. Let the workers go over first, and back
  last.

## Upgrading to 1.34

This part is for an application that runs on Daravel 1.33.x, whether it stops at
1.34 or goes on to a later one. It names every breaking change of 1.34. Each item
begins with what to do, and concerns you only when you use what it names. 1.34
requires Dart 3.14 or later, as 1.33 does. An application still on 1.32 does
[Upgrading to 1.33](#upgrading-to-133) below first.

The steps are [those above](#the-steps). To stop at 1.34, name
`">=1.34.0 <1.35.0"` for every Daravel package by hand and run `dart pub upgrade`:
`^1.34.0` takes the later ones too. 1.34 has no migration of its own, and no setting
that you must change.

Look at one thing first: **a body of `DB.transaction` that ends its transaction
itself**, with `ROLLBACK` or `COMMIT` as SQL
([below](#what-changes-in-134)). `dartisan upgrade` names the files with such SQL.

### What changes in 1.34

- **Roll back a transaction by throwing in its body, not with `ROLLBACK` as SQL.**
  A body of `DB.transaction` that sent `ROLLBACK` or `ABORT`, also in a script or as
  `ROLLBACK AND CHAIN`, and then returned, was told success, and its
  `DB.afterCommit` callbacks, queued jobs among them, ran for work that is not in
  the database. It now gets a `StateError` that names the statement, and the
  `DB.afterRollback` callbacks run. The last end counts: `COMMIT` after it is a
  success, `ROLLBACK` after a `COMMIT` is not. To hide the error from the caller,
  throw an exception of your own and catch it around `DB.transaction`
  ([Database](database.md#ending-a-transaction-with-sql)). On SQLite most such bodies
  got an error before too, "cannot commit - no transaction is active".

  `dartisan upgrade` names the files. To find the lines, also in lower case and in
  scripts of several lines:

  ```bash
  git grep -niwE "rollback|abort|commit" -- '*.dart' '*.sql'
  git grep -niE '(\([^a-z]|; *)end(;|[^(a-z][,)]|$| (transaction|work|and))|^ *end *;' -- '*.dart' '*.sql'
  git grep -niE '(\(.|^ *|; *)execute ([a-z0-9_]+([^a-z0-9_ (]|$| using)|immediate)' -- '*.dart' '*.sql'
  ```

  Most of what the first one shows will be comments and names. The second finds
  `END`, another word for `COMMIT` on PostgreSQL and SQLite, and also shows the end of
  a trigger or a function. The third finds a prepared statement of MySQL and MariaDB,
  of which nobody can say how it ended the transaction. Look at SQL in your packages
  too, and at each `catch` that sends a `ROLLBACK` and throws an error to have
  `attempts:` try again: such a body is not run again.
- **Rows written after `ROLLBACK AND CHAIN` or `ROLLBACK; BEGIN` are no longer saved**
  when the body leaves that second transaction open and returns. 1.33 committed it;
  now it is rolled back with the `StateError`. Give that work a `DB.transaction` of
  its own, after the first one.
- **The `StateError` does not say that nothing was saved**, nor does a
  `DB.afterRollback` callback. An earlier `COMMIT`, what a script did after its
  `ROLLBACK` without a `BEGIN`, and a write on another connection stay. Do not simply
  repeat the work, and check callbacks that undo something outside the database.
- **`DB_PGSQL_CLIENT=package` and SQLite: write nothing after a `COMMIT` or
  `ROLLBACK` as SQL in the same body.** It is saved at once and on its own, as in
  1.33: a body that sends `ROLLBACK`, inserts a row and returns gets the
  `StateError`, and the row is there. Daravel's PostgreSQL client and the
  driver for MySQL and MariaDB refuse such a write.
- **MySQL and MariaDB: call a procedure that commits outside `DB.transaction`**
  (`git grep -niw "call" -- '*.dart' '*.sql'`). When it has ended the transaction,
  nobody can say whether by `COMMIT` or `ROLLBACK`, and that is the same
  `StateError`; it was a success.
- **PostgreSQL: a `COMMIT` as SQL after a statement that failed** is that error too
  when the script goes on, as `COMMIT AND CHAIN` or `COMMIT; BEGIN`. The server
  answers it with `ROLLBACK`; it was a success.
- **SQLite: a body that ends with `COMMIT` as SQL is a success.** The row was saved
  before too, but the caller got "cannot commit - no transaction is active". After
  `COMMIT; BEGIN`, `attempts:` no longer runs the body again.
- **PostgreSQL behind PgBouncer: a read that PgBouncer cut off is a `503`**
  (`DatabaseUnreachableException`), no longer a `500`, and so is a transaction. A
  write outside a transaction that was cut off throws an `UnknownWriteException`: it
  may have happened, so look at the data before you repeat it
  ([Database](database.md#when-the-server-is-gone)).
- **PostgreSQL: a `DB.transaction` inside another fails when its savepoint is gone**,
  after `COMMIT AND CHAIN`, `ROLLBACK AND CHAIN`, or a `ROLLBACK TO` or `RELEASE` of a
  savepoint that you set before it. Only 1.33.0 told it success: it is an error
  in 1.32, since 1.33.1, and with `DB_PGSQL_CLIENT=package`.
- **PostgreSQL: the queries of a trigger may run with another plan.** When a plain
  write outside a transaction sets it off (an `INSERT` of values, an `UPDATE` or
  `DELETE` by the primary key), they run under `plan_cache_mode = auto`, the default
  of PostgreSQL, and no longer under `force_custom_plan` as in 1.33. After five runs
  the server may keep one plan for all values, and that can be slow where a few
  values are much more frequent than others. Give such a function the setting:

  ```sql
  ALTER FUNCTION my_trigger() SET plan_cache_mode = force_custom_plan;
  ```

  A function that reads the setting and puts it back with `set_config(..., false)`
  leaves the session at `auto`: use the clause above or `SET LOCAL`. The log of the
  server and `pg_stat_statements` now show a `set_config` in front of each such
  write. Nothing changes with `DB_STATEMENT_CACHE_SIZE=0` or
  `DB_PGSQL_CLIENT=package` ([Database](database.md#what-a-connection-keeps)).
- **A database driver of your own: new names** in
  `package:daravel/database_driver.dart` are `BodyEnd`, `BodyEnds`, `SeenEnds` and
  `SavepointExecutor`. Rename yours, or hide them in the import (`hide BodyEnd`),
  where `dart analyze` reports a clash.
- **A class of your own called `StopCensus` or `ServerTransportCounted`** clashes
  with a new one of Daravel. Where `dart analyze` reports it, hide Daravel's in the
  import: `import 'package:daravel/daravel.dart' hide StopCensus;` (the same for
  `package:daravel/http.dart`).
- **`LOG_STACK=daily` with several isolates or processes: replace every process of
  1.33 that writes to the same `storage/logs`.** From 1.34 the writers of a file take
  turns, and the lines that they wrote over one another, more than a third at a high
  rate, are kept. A process of 1.33 takes no turns: as long as one runs beside them,
  as in a rolling deployment with a shared `storage/`, or a forgotten `queue:work`,
  lines of both versions are lost. So the file, and what counts its lines, grows
  after the upgrade without more being logged: look at the disk and at alerts on the
  number of lines. A file that `logrotate` moves away is made anew within a second,
  so `copytruncate` or a restart after it is not needed.
- **Each stop writes one more line**, which says what became of every connection:
  a `warning` when a request was lost or may have been, else an `info`. Look at
  your alerts if they count warnings during a deploy
  ([Deployment](deployment.md#what-became-of-every-connection)).

### Back to 1.33

What this part asks for works with 1.33 too, so that code can stay.

- **On the server**, point `current` at the previous release and restart the
  server, the workers and the scheduler ([Deployment](deployment.md#vps-with-systemd-and-caddy)).
- **In the project**, put back `pubspec.yaml` and `pubspec.lock` from before the
  upgrade, and run `dart pub get --enforce-lockfile`. A bundle built with 1.34 must
  not be deployed any more: build again.

1.34 has no migration of its own, so there is none to roll back. Servers and workers
of both versions can run side by side on one database and one Redis while you change
over, and while you go back; only lines of a daily log file that they share are lost
meanwhile.

## Upgrading to 1.33

This part is for an application that runs on Daravel 1.32.x, whether it stops at
1.33 or goes on to a later one. It names every breaking change of 1.33. Each item
begins with what to do, and concerns you only when you use what it names. 1.33
requires Dart 3.14 or later, as 1.32 does. An application still on 1.31 does
[Upgrading to 1.32](#upgrading-to-132) below first.

The steps are [those above](#the-steps). To stop at 1.33, name
`">=1.33.0 <1.34.0"` for every Daravel package by hand and run `dart pub upgrade`:
`^1.33.0` takes the later ones too. 1.33 has no migration of its own.

Look at one thing first, whatever your application uses: **a singleton that
takes something of one request** no longer does so silently
([below](#a-singleton-takes-nothing-of-one-request)). `dartisan doctor` finds
them.

### 1.33: what can stop the start

- **S3: fill in the `AWS_*` values of a default disk with a name of its own.**
  With `withS3(disk: 'media')` and `FILESYSTEM_DISK=media`, the application does
  not boot while the key, the secret or the bucket is missing, or
  `AWS_VISIBILITY` is neither `private` nor `public`. That held for the name `s3`
  only. Where the bucket is not used, name another `FILESYSTEM_DISK`.
- **PostgreSQL without TLS: does the server ask for the password in clear text?**
  That is `password` in `pg_hba.conf`, or `auth_type = plain` of PgBouncer. The
  connection now fails before the password is sent, unless the server is on a
  loopback address or a Unix socket. Turn TLS on (`DB_SSLMODE=require` or
  `verify-full`), or accept it with `DB_REQUIRE_AUTH=password`
  ([Database](database.md#how-postgresql-may-ask-for-the-password)). SCRAM and
  md5 are as before.
- **MySQL and MariaDB: look for `DB_SOCKET` in `.env`.** One that came from Laravel was
  ignored; now it wins over `DB_HOST`, and over the host of a `DB_URL`. Leave it empty
  to stay with TCP.

### 1.33: what fails while it runs

- **Register a service that takes something of one request with `scoped`**, or
  let the singleton keep the container
  ([below](#a-singleton-takes-nothing-of-one-request)). The request that asks for
  the singleton first now gets a `ScopeRequiredException`, a `500`.
- **`await` every query of a `DB.transaction`** (`dartisan lint`,
  `unawaited_in_db_transaction`). When one that the body left behind fails, the
  transaction now rolls back and throws; the rest was committed. A job, a mail or
  a `Cache.add` in the database that is left behind counts too. To commit
  without the job, put `catchError` or `ignore()` on `Queue.dispatch`. To keep
  going after a query that may fail, `await` it and catch its error in the body
  ([Database](database.md#querying)).
- **A database that is gone is a `503` with `Retry-After`, no longer a `500`.** Let an
  alert on `500` count `503` too, or watch `/up/ready`. A client may repeat such a
  request: keep its writes in one transaction, or make the route `.idempotent()`. A
  write that may have happened stays a `500`
  ([Database](database.md#when-the-server-is-gone)).
- **Catch `DatabaseUnreachableException`, not the driver's error**
  (`git grep -nE "on (SocketException|ServerException|MySQLClientException)"`), around
  `DB.connection()`, the first query of a process or the start of a transaction. The
  driver's error is its `previous`. An `on QueryException` catches it as well.
- **Does your error page set the status by the type of the error?** Take it, and the
  headers, from `e.statusOf(error, request)`
  ([An error page of your own](responses.md#an-error-page-of-your-own)).
- **A `POST` whose session cannot be saved is a `500` without `Retry-After`, with
  sessions in Redis or a cache store too.** It was a `503`, and a client that
  repeated it wrote twice what the route had saved. A `GET` stays a `503`
  ([Sessions](sessions.md#when-the-store-is-gone)).
- **Read the body before the answer** (`git grep -n "terminate("`). A handler past
  its timeout or a `terminate()` that is the first to read it gets a `StateError`;
  it was an empty body
  ([Operations](operations.md#requests-past-their-timeout)).
- **End a transaction by returning or throwing, not with `COMMIT` or `ROLLBACK`
  as SQL** (`git grep -nE "'(COMMIT|ROLLBACK)"`). On PostgreSQL the later
  statements of that body fail, and so does the transaction. A migration goes on
  as before. On PostgreSQL, MySQL and MariaDB, `attempts:` no longer runs such a
  body again, also not for a deadlock after a `ROLLBACK`.
- **MySQL and MariaDB: send nothing to the executor of a driver's own `transaction`
  once its body has returned**, from a timer for example. That is a
  `MySQLClientException` now; such a statement ran outside the transaction. Send it
  to the driver, or `await` it in the body. `DB.transaction` refused it already.
- **`chunkById`: select its column** (`git grep -n "chunkById("`), or name it with
  `alias:`. Without it, the call is a `StateError` after the first page, also when
  that is the only one.
- **Redis: send `MULTI` … `EXEC` as one `pipeline`**
  (`git grep -nE "'(MULTI|EXEC|DISCARD|WATCH|UNWATCH|SELECT)'"`). `Redis.command`
  refuses each of them with an `UnsupportedError`, since all callers of an isolate
  share the connection. To read between `WATCH` and `MULTI`, open one with
  `Redis.connection().dedicated()` and close it afterwards; in a Redis Cluster use
  `dedicated(key: ...)`. Choose the database with `REDIS_DB`.
- **Redis: `SUBSCRIBE`, `MONITOR`, `AUTH`, `QUIT` and the like are refused too**,
  in `command()` and in `pipeline()`. Use `Redis.subscribe`, the user and password
  in the configuration, and `close()`.
- **Await what a Redis pipeline with `MULTI` or a blocking command builds on.** It
  runs beside the other commands, no longer behind them, on a connection of its
  own. At most eight with `MULTI`, `WATCH` or `SELECT` run at a time in an isolate;
  one that waits longer than `REDIS_COMMAND_TIMEOUT` for its turn fails, and
  nothing of it was sent.
- **Answer with a status from 200 on** (`git grep -nE "status: 1[0-9]{2}\b"`). A
  handler that answers with one below, such as `103`, gives a `500`.
- **JWTs of another issuer: is `sub` a text or an integer?** The JWT guard refuses a
  token whose `sub` is something else, `7.0` and an integer past 64 bits included.
  With the codec, `JwtClaims.subject` is `null` then: check it before a query.
- **SQLite: name the key of a table whose key is not `id`**
  (`git grep -n "insertGetId("`), with `idColumn:`. `insertGetId` returns what the
  row holds in that column, no longer the number of the row. A table without the
  column and without an `INTEGER PRIMARY KEY` refuses the insert: use `insert`.
- **A job whose middleware waits needs a longer `timeout`**: the time of the
  middleware counts, as in Laravel.
- **A write to the `process` cache that ends with a `CoordinatorTimeoutException`
  is not done.** It could still be done later. Try again if the value matters.
- **`dartisan mcp:app` keeps to `MCP_MAX_BODY`, `MCP_MAX_BATCH` and
  `MCP_MAX_JSON_DEPTH`.** Raise them for a client that gets error `-32600`.
- **In a test, `assertRedirect('/login')` fails without a `Location` header.**
  `assertRedirect()` asks for the status only.

### 1.33: what gives another result, without an error

- **Jobs, broadcasts and `DB.afterCommit` wait for a transaction on a named
  connection too** (`git grep -n "connection: '"`), and a rollback drops them.
  `Queue.dispatch` awaited in one gives `null`, not a job id. To push at once, use
  `Queue.dispatch(job).beforeCommit()`, or `afterCommit: false` for a broadcast.
- **A transaction on another connection inside `DB.transaction` no longer hides the
  outer one** ([below](#a-transaction-inside-one-on-another-connection)).
- **Tables on a connection of their own: move them.** Only when
  `ACTIVITY_LOGGER_DB_CONNECTION`, `HORIZON_STORE_CONNECTION`,
  `SESSION_CONNECTION` or `REVERB_SCALING_CONNECTION` names another connection than
  the default ([below](#tables-on-a-connection-of-their-own)).
- **PostgreSQL: `now()` in a transaction is the time of its first statement**, not
  of the call of `DB.transaction`, since `BEGIN` goes out with that statement. Read
  the time first where the start matters.
- **PostgreSQL: set `DB_STATEMENT_CACHE_SIZE=0` while you change the type of a
  column** of a running application. Each isolate can otherwise fail one
  transaction that reads the column, because its connections keep statements made
  for the old type. When the column becomes narrower or gets another kind of type,
  a condition on it can also find other rows, without an error, for up to a minute
  after the change, and with 1.33 until you restart the application
  ([details](database.md#what-a-connection-keeps)).
- **Register `DB.listen` before the first query.** A query on an open connection is
  sent before the call returns, so a listener added right after it does not hear it.
- **`required_if` and `required_unless` read the text `'false'` of a `boolean` field
  as false** (`git grep -nE "required_(if|unless):[^']*(true|false)"`). With
  `flag=false` from a form it was the other way round: take out a value you swapped
  for that.
- **`contains` compares as PHP's `in_array`, and `doesnt_contain` compares as text**
  (`git grep -nE "contain(s|):|Rules\.(contains|doesntContain)"`). `contains:1`
  accepts `[true]`; for a list of booleans write `contains:0` for false.
  `doesnt_contain:1` now refuses `[1]` and `[true]`.
- **Google Calendar: give `list` a period or a `max:`**
  (`git grep -nE "alendar.*\.list\("`). It returns every event, no longer 250 at
  most. `from: DateTime.now()` now means that wall clock time in `APP_TIMEZONE`:
  pass `Clock.nowUtc()`.
- **Activity log on PostgreSQL: a JSON column in `useAttributeRawValues` is logged
  as text**. Code that reads old and new entries decodes the value when it is a
  string.
- **Load shedding refuses sooner in a storm.** With `HTTP_MAX_QUEUE_DELAY` (500 ms in
  production) a line that keeps growing gets its `503` within a second, also with
  `HTTP_MAX_CONCURRENCY=auto`, and a database that stands still gives a `503` before
  `DB_CONNECT_TIMEOUT`. Look at an alert that counts them.
- **A queue connection with a name of its own is called by that name** in
  `JobContext.connection`, in the queue's events and in `failed_jobs`. Concerns you
  only with a `withQueueDriver('tenant_b', ...)` of your own. A row that 1.32 wrote
  names the driver there (`redis`, `database`), and `queue:retry` pushes its job onto
  the connection of that name. Put the right name into the row first:
  `update failed_jobs set connection = 'tenant_b' where uuid = '...'`.
- **`SESSION_DRIVER=file` or a `file` cache store: run all processes of the
  application as one user**, the commands you type on the server too. On Linux and
  macOS a session is now saved and ended under a lock file as well,
  `.daravel-remove.lock` in the directory of the sessions (`mutex/forget.lock` in that
  of the cache). When another user made it, the server logs a warning that names the
  file, and each isolate waits only for itself. Give the file to the user
  of the server, or delete it.
- **`DARAVEL_ENGINE=native`: short reads share a connection when the pool is
  taken.** Set `DB_PGSQL_SHARED_READS=0` or `DB_MYSQL_SHARED_READS=0` when a view,
  an operator or a cast in your queries calls a function of your own that writes,
  takes a lock or changes a setting
  ([Database](database.md#short-reads-that-share-a-connection)).
- **`DARAVEL_ENGINE=native` runs on Daravel's own core where the build has its
  library**, no longer on `relic_native`. A build fetches the library where one is
  released for the platform, also for a server on `dart:io`, and tries for up to five
  seconds where nothing can go out. `HTTP_NATIVE_BACKEND=relic` goes back, without a
  new build; `core: false` under `hooks: user_defines: daravel_native:` in
  `pubspec.yaml` fetches nothing. On the core:
  - `HTTP_NATIVE_MAX_CONNECTIONS` counts in each isolate, no longer in the whole
    process: divide it by `APP_ISOLATES`;
  - a chunked request body is served, also with `HTTP_NATIVE_CHUNKED_BODIES=false`,
    and one with a trailer gets a `400`;
  - a request whose target is a whole URL with another host than `Host` gets a `400`;
  - a client that takes nothing of its answer for 60 seconds is disconnected
    (`HTTP_NATIVE_SEND_TIMEOUT`);
  - a body reaches the route while it still arrives, so a slow upload counts in
    `HTTP_MAX_IN_FLIGHT`;
  - WebSockets work, and a worker that is lost is replaced alone.

  [Daravel's own core](deployment.md#daravels-own-core) has the whole list.

### 1.33: new names

Rename yours, or hide the package's name in the import, where `dart analyze`
reports a clash:

- `package:daravel`: `ClientSockets`, `DatabaseUnreachableException`,
  `TransactionEffect`, `UnknownWriteException`, `UnreachableErrors`,
  `JobStillQueuedException`, `JsonCell`,
  `JsonCellForm`, `JsonCells`, `MissingTableErrors`, `PoolWaitTeller`,
  `PostgresClient`, `RawSocketOpener`, `ReplacingFailedJobProvider`,
  `ReservationQueueDriver`, `ReservationReclaimableQueueDriver`,
  `ReservationState`, `ServerTransportUpgradable` and `UnknownCommitException`
- `package:daravel_native`: `nativeTransport`
- `package:daravel_session`: `RenewingSessionHandler`

### A singleton takes nothing of one request

A singleton is made once in each isolate, by the first request that needs it. When
its factory took the tenant, the user or the session, every later request got
those of the first one. Now the container refuses it. `dartisan doctor` makes each
singleton in a request of its own, and says which ones do that and where:

```text
[FAIL] Singleton Reports takes what belongs to one request
         The singleton [Reports] asked for [Tenant] while it was being built (Reports -> Tenant). …
         In bootstrap/app.dart:24.
```

There are three ways out:

```dart
c.singleton((c) => Reports(c.make<Tenant>())); // refused

c.scoped((c) => Reports(c.make<Tenant>()));    // one for each request
c.singleton((c) => Reports(c));                // asks c.make<Tenant>() in its methods
c.singleton((c) => Reports(c.make<Tenant>()), keepsScoped: true); // as it was
```

- **`scoped`** is right for most services. Whatever takes it has to be `scoped` too,
  or keep the container.
- **Keep the container** when the service is expensive to make or holds state for
  all requests. Call `c.make<Tenant>()` in the method, not in the constructor.
- **`keepsScoped: true`** only where the value is the same for every request.

`doctor` runs no middleware, so two kinds it cannot name. Read them yourself
(`git grep -nE "singleton[(<]"`): a factory that takes a session, a user, a locale
or a `Context` value only when there is one, and an `async` factory that reads
`Request.current` after an `await`, where it is `null`. A singleton it could not
make is a note, with the reason.

What a factory starts and leaves running, a timer or a loop, has no request any
more. `Context.add`, `Log.withContext` and `setCurrentLocale` throw a `StateError`
there: call them in the request. A test for your own project:

```dart
final failed = await app.buildSingletons();
expect(failed.values.whereType<ScopeRequiredException>(), isEmpty);
```

### A transaction inside one on another connection

Concerns you only when a `DB.transaction(..., connection: 'legacy')` runs inside a
`DB.transaction` on the default connection, or the other way round.

- Queries of the inner body on the outer connection are part of the outer
  transaction now, as in Laravel, with models, the `database` cache, its locks and
  the `database` queue. They were outside of it and stayed after its rollback. Write
  a row that must stay, such as an audit line, after the outer transaction, or on a
  connection of its own.
- `DB.inTransaction` and `DB.transactionLevel()` count the outer one there.
- Give the inner transaction `attempts:` of its own. Those of the outer one no
  longer run its body again for a deadlock on the other connection.
- Once a body is given up, because its `timeout:` passed or it was cancelled, every
  query it still sends fails, on every connection. Write a log line after
  `DB.transaction` has thrown.
- Set `QUEUE_UNIQUE_LOCK_STORE=redis` for unique jobs in a queue outside the
  database: a lock in the database goes with the rollback of the outer
  transaction, though the job is queued already.

### Tables on a connection of their own

The migration of each of these features now makes its tables on the connection that
the feature is set to. It made them on the default one, where the feature did not
look. An application that has run the migration keeps them there, and `migrate` does
not move them. If you made the tables on the right connection yourself, or Laravel
did, there is nothing to do. Otherwise delete the row of the migration on the
default connection, then run `dartisan migrate`:

```sql
delete from migrations where migration = '2026_10_29_000000_create_sessions_table';
```

| Setting | Migration |
| :-- | :-- |
| `ACTIVITY_LOGGER_DB_CONNECTION` | `2026_10_28_000000_create_activity_log_table` |
| `HORIZON_STORE_CONNECTION`, with `HORIZON_STORE=database` | `0001_01_01_000010_create_horizon_tables` |
| `SESSION_CONNECTION`, with `SESSION_DRIVER=database` | `2026_10_29_000000_create_sessions_table` |
| `REVERB_SCALING_CONNECTION`, with the `database` driver | `0001_01_01_000003_create_broadcasting_tables` |

The old tables on the default connection stay; drop them when you do not need their
rows. `migrate:rollback` and `migrate:reset` drop the tables on the other connection
only when they are empty, those of Pulse too, and the log names the statement for
the others.

### Back to 1.32

Your code goes back together with the packages, since code that uses something new,
such as `keepsScoped:`, does not compile with 1.32.

- **On the server**, point `current` at the previous release and restart the
  server, the workers and the scheduler ([Deployment](deployment.md#vps-with-systemd-and-caddy)).
- **In the project**, put back the revision from before the upgrade, with its
  `pubspec.yaml` and `pubspec.lock`, and run `dart pub get --enforce-lockfile`. A
  bundle built with 1.33 must not be deployed any more: build again.

1.33 has no migration of its own, so there is none to roll back.

While servers of both versions run, as in a rolling deploy:

- **Run `queue:retry` from the new version.** That of 1.32 also pushes a job that a
  worker still has, and with Redis the job can be lost.
- **Reverb with `REVERB_SCALING_ENABLED`:** both share the tables and keys. The names
  in `broadcast_servers.server` and `broadcast_members.server` end with
  `#<life>` for a server of 1.33: a query of your own compares what is in front of
  the `#`.

## Upgrading to 1.32

This part is for an application that runs on Daravel 1.31.x, whether it
stops at 1.32 or goes on to a later one. It names every breaking change of
1.32. Each item begins with what to
do, and concerns you only when you use what it names. The complete list is
the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
1.32 requires Dart 3.14 or later, as 1.31 does. An application still on 1.30
does [Upgrading to 1.31](#upgrading-to-131) below first, and one on 1.29
[Upgrading to 1.30](#upgrading-to-130) before that.

Going from 1.29 straight to 1.32, check these first. They reach a server without a
change to its code or its settings:

| Look at | Because | Since |
| :-- | :-- | :-- |
| `APP_ISOLATES` | unset, a server starts one isolate per processor, and all that runs in the web process runs once in each ([below](#1-app_isolates-and-cache_store-have-new-defaults)) | 1.30 |
| `TRUSTED_PROXIES` | the framework reads it by itself ([below](#3-requestip-behind-a-proxy)) | 1.30 |
| Your error page | it answers while Redis is down too ([below](#132-what-fails-while-it-runs)) | 1.31 |
| `APP_KEY` | one repeated byte stops the start ([below](#an-app_key-of-one-repeated-byte-does-not-boot)) | 1.32 |
| `DB_SSLROOTCERT` | without `DB_SSLMODE` it now means `verify-full` ([below](#132-what-can-stop-the-start)) | 1.32 |

The searches are `git grep`, which works the same in every shell and looks
at the files git tracks. A search that finds nothing means the item does
not concern you, unless the item says otherwise.

### 1.32: what can stop the start

- **Replace an `APP_KEY` of one repeated byte**, such as `base64:AAAA...A=`, in
  every environment ([below](#an-app_key-of-one-repeated-byte-does-not-boot)).
- **PostgreSQL: check `DB_SSLROOTCERT` without `DB_SSLMODE`**, also
  `?sslrootcert=` without `sslmode` in a URL. It now means `verify-full`; the
  connection had no TLS. If it fails, the server has no TLS, or its certificate is
  not from that CA or does not name `DB_HOST`. Correct that, or keep what you had
  with `DB_SSLMODE=disable`
  ([Database](database.md#tls-to-the-database-server)).
- **MySQL and MariaDB: look for `MYSQL_ATTR_SSL_CA` beside an empty
  `DB_SSLROOTCERT=`** and no `DB_SSLMODE`. The CA now counts: the connection uses
  TLS and checks the certificate and the host name. For a server without TLS,
  remove it or set `DB_SSLMODE=disable`.
- **Share the state of a cache store of your own**, with `APP_PROCESSES` above 1
  or `APP_CLUSTERED=true` (`git grep -nE "withCacheStore|extend\("`). The server
  does not start when `CACHE_STORE`, `CACHE_LIMITER`, `QUEUE_UNIQUE_LOCK_STORE`
  or `idempotent(store:)` names one whose values or locks the processes do not
  share. Name `database` or `redis`, or accept it with
  `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`. A store that writes to the disk
  implements `MachineCacheStore` as well, which is enough for `APP_PROCESSES`
  but not for `APP_CLUSTERED`. `dartisan doctor` fails for it before the deploy
  ([Several processes](deployment.md#several-processes)).
- **Rename a session guard with a dot in its name**, such as `my.app`
  ([below](#a-session-guards-name-cannot-hold-a-dot)).
- **Delete a `.env.encrypted` that is empty or holds only comments**, also
  `.env.<APP_ENV>.encrypted`. Where the key to decrypt it is set, the application
  does not boot.
- **Reverb: write `rate_limiting` as an object**,
  `{"enabled": true, "max_attempts": 60}`, or leave it out. Look into
  `REVERB_APPS` and the table `reverb_apps`. Another value, such as `true` or
  `60`, was no limit; now it stops the boot, or closes the clients of that row
  with `4100`. `"terminate_on_limit": "true"` or `1` now counts, and closes a
  client past the limit.
- **List each application once in `ListAppProvider`**
  (`git grep -n ListAppProvider`): two with one id or one key stop the boot.
- **Reverb on several servers: run `dartisan migrate`.** With
  `REVERB_SCALING_ENABLED=true`, applications that come from `REVERB_APPS`,
  `reverb_apps` or `withBroadcasting(apps:)` alone now need the tables of
  `CreateBroadcastingTables` too, or the driver that `REVERB_SCALING_DRIVER`
  names. The server starts without them, but `Broadcast.send` throws, and a client
  that subscribes is closed with `4100`.
- **Take out `QueueConfig.check`** (`git grep -n "QueueConfig.check"`): it is
  gone, and the server does this check by itself.
- **With `APP_PROCESSES` above 1, let systemd or a restart policy start the
  server again**: it ends with exit code 1 when none of its processes serves and
  five starts in a row failed.
- **Allow `postgres: ^3.8.0`** when your own `pubspec.yaml` names that package
  (`git grep -n "postgres:" -- "*pubspec.yaml"`). `daravel` needs it now, and
  `dart pub upgrade` finds no solution otherwise.

### 1.32: what fails while it runs

- **Does your error page or its layout read the session?** Search where your views
  and `withExceptions` are:
  `git grep -nE "sessionOrNull|request\.session|Session\.current" -- lib bootstrap`.
  A layout that shows a flash message does. With sessions in Redis or in a cache
  store, that read throws while the store is down, so the error page fails too.
  1.31 then answered a bare JSON `500`, or the second error; 1.32 sends the status
  and the `Retry-After` of the first error, but not your page. To show it, ask
  `session.isUnavailable` before you read
  ([An error page of your own](responses.md#an-error-page-of-your-own)).
- **Does a renderer answer by throwing, or use the database or Redis?** What
  `e.render<MyError>(...)` throws now counts as a renderer that failed, and the
  answer is the one `MyError` has by itself, a `500`. Before, the second error could
  be answered: `throw const ServiceUnavailableHttpException()`, an exception with a
  renderer of its own, or a full pool, which gave a `503`. To answer otherwise,
  return a response, or call `abort(503)`. A renderer that calls `abort`, or throws
  an `HttpException` below 500 or a failed validation, answers with it as before,
  once: when the renderer of that one throws too, the first error is answered.
- **Look for `is not registered` in the log or in `dartisan doctor`.** `AUTH_GUARD`
  unset means `token`. When you register only another guard, such as `web`,
  `Gate`, the dashboards and rate limits take a signed-in user for a guest: a `403`
  without a reason. That is not new, but it is said now, once when the server or a
  `dartisan` command boots the application. Set `AUTH_GUARD=web`, or the guard your
  routes name. `doctor --production` prints it as a note and does
  not fail.
- **Do not use `DB`, a model or `Redis` after `app.shutdown()`**
  (`git grep -n "shutdown()" -- test`): it is a `StateError`, where a new
  connection opened. In a test, query first. A `withShutdown` hook that uses
  Redis belongs in `ShutdownPhase.flush`, the default; a log handler that writes
  to Redis needs such a hook for its last lines.
- **Call `Payment.checkout` after the transaction, not inside it**
  (`git grep -n "Payment.checkout"`): inside, on any connection, it is a
  `StateError` before the gateway is asked. Move it behind the
  `await DB.transaction(...)`, or into `DB.afterCommit`
  ([Payments](payments.md#taking-a-payment)).
- **Schedule `payment:check --starting` every hour** if you call
  `Payment.checkout`:
  `schedule.command('payment:check', ['--starting']).hourly()`. A checkout whose
  gateway did not answer leaves a `pending` row, which this brings up to date or
  ends. The command needs `...paymentCommands`, from
  `package:daravel_payments/commands.dart`, in `bootstrap/commands.dart`
  ([Reconciling](payments.md#reconciling)).
- **Check the values you make URLs of**
  (`git grep -nE "signedUrl\(|routeUrl\(|\.url\(|Routes\."`). These are an
  `ArgumentError` now, where the URL led to another route or to none:
  - an empty text for a required parameter, or a `.` or `..`;
  - for a parameter of a domain (`{tenant}.example.com`), anything but 1 to 63
    letters, digits, `-` and `_`, or a value its `where` does not allow. An
    international name goes in as `xn--…`;
  - `signature` or `expires` in the `query:` of `signedUrl`. For a link that
    ends, use its `expires:`.
- **Send signed links anew whose path begins with `//`**: they no longer verify.
  `signedUrl` made them for a route such as `/{path*}` with a value that begins
  with `/`.
- **Register a `router.fallback()` outside of the domain group too**
  (`git grep -n "fallback("`) when it should answer on every host, for example
  for a health check by IP address. In a group with a `domain` it now answers on
  the hosts of that domain only.
- **SMTP: check the port and the scheme of a server that wants a login.** The
  login is sent only when the server offers `AUTH`, with TLS after `STARTTLS`.
  One that wants it and does not say so now refuses the message, often with `530`.
- **Extend an `HttpClient` you wrote by hand** for
  `HttpClientFactory(clientFactory:)`, as in a test: its requests need the setter
  `followRedirects` and `headers.set`, its responses `isRedirect`. Without them
  every request is a `NoSuchMethodError`, since `Http` follows redirects itself.
- **Await each `Queue.dispatch` of a unique job inside a transaction.** When the
  lock store is down, the transaction now rolls back also when nothing awaits the
  dispatch. To commit without the job, write `Queue.dispatch(job).ignore()`.
- **Do not start a transaction in a database listener**
  (`git grep -nE "DB\.(listen|whenQueryingForLongerThan)|Transaction(Beginning|Committed|RolledBack)"`)
  unless it has ended when the body around it returns: that body now always
  rolls back.
- **Make no slow call inside a transaction that `DB.afterRollback` starts**
  (`git grep -n "afterRollback"`): after ten seconds without a query it rolls
  back when other work waits for it. Await a nested transaction before a query
  that needs what its callbacks did.
- **MySQL and MariaDB: use `DB.transaction`** in place of `START TRANSACTION`,
  `BEGIN` or `SET autocommit = 0` in a call of its own
  (`git grep -niE "start transaction|begin['; ]|autocommit|call " -- '*.dart'`
  finds more than these). A call that leaves a transaction open, a procedure
  too, is a `QueryException` and is rolled back. `autocommit` no longer reaches
  the next query, and nothing fails then: each query commits by itself.
- **MySQL and MariaDB with `HTTP_CANCEL_ON_TIMEOUT=enforce`: do not leave a
  query behind in a handler.** One that the handler starts and answers without
  waiting for can now be stopped at the request's timeout; it ran to its end. Since
  1.33 it runs on again, up to the query timeout. The lint
  `unawaited_futures` finds those in an `async` handler. Await the query, or start
  it in `request.defer`, a queued job or `CancellationToken.uncancellable`
  ([Operations](operations.md#requests-past-their-timeout)).
- **PostgreSQL: a migration that begins with `SET TRANSACTION`**
  (`git grep -ni "set transaction"`) fails, since `migrate` asks for its lock
  first in the same transaction. Give the migration
  `bool get withinTransaction => false` and open the transaction in it.
- **PostgreSQL: read a date from the year 275760 on as text.** A date cast throws
  a `FormatException` for it, where it gave null.
- **PostgreSQL: bind the words of a `tsquery` as text.** A `DateTime` bound there
  was read as a quoted word and is refused now.
- **With `CACHE_LIMITER=database`, call `RateLimiter.attempt` before a
  transaction, not inside it** (`git grep -niE "limiter.*\.attempt\("`). Inside a
  `DB.transaction` on the same connection it now throws an error of the database
  that ends the transaction, also with `failClosed: true`: on PostgreSQL every
  error of a query, elsewhere a deadlock, for example. It counted by itself before
  ([Rate limiting](routing.md#rate-limiting)).
- **`CACHE_STORE=database`: look for cache keys that can be longer than 255
  characters**, `CACHE_PREFIX` included, such as one made of a URL. `Cache.put`,
  `remember` and `forever` now throw an `ArgumentError` for one, as `add` did.
  SQLite kept such a key until now; the other databases refused it or cut it. Use
  a hash of it as the key.
- **`Cache.flushLocks()` on a store of another package** is an
  `UnsupportedError` when the store has no `LockFlushingCacheStore`. It released
  nothing before.
- **`daravel_mysql` in `client` timeout mode: catch `StatementTimeoutException`**
  (`git grep -n MySQLClientException`). It is the `previous` of the
  `QueryException` now, as in the other mode.
- **Tests: `assertJsonStructure(structure, path)`** fails when nothing is at
  `path`, also for an empty structure.
- **Name the column of a raw aggregate** on a query with `having`: with a join,
  `sum(DB.raw('id'))` is refused as ambiguous when two tables have the column.
  Say which one is meant with `select(['orders.id'])`. With `distinct()` it now
  reads the distinct values of the column, not of the rows.
- **Teobiefy: let `encryptResponse` decide on the route**, not on what the
  handler sets: it is asked before the handler too. A write without an object as
  its body and with an unknown `X-Session-Id` now gets its `409` before the
  handler, also when the answer would have had nothing to encrypt. A client that
  shakes hands on a `409` needs no change.
- **Beside Laravel, look for an old maintenance entry before the upgrade** if
  both keep maintenance mode in one `cache` table
  (`APP_MAINTENANCE_DRIVER=cache`, the same `CACHE_PREFIX`): Daravel is now down
  when Laravel is. If Laravel was left down for good, delete the row with the
  key `<CACHE_PREFIX>illuminate:foundation:down`, or run `dartisan up` after the
  upgrade ([Several servers](deployment.md#several-servers)).
- **Add `RestartSec=2` to your systemd units** for `queue:work` and
  `schedule:work`. A worker with a job past its timeout now ends in more cases,
  and with systemd's default five ends within 10 seconds are the last.
- **Insert and upsert on a query without conditions**
  (`git grep -nE "\.(insert|insertOrIgnore|insertGetId|upsert)\("`, then look for a
  `where`, a join or a limit before it, a relation's builder too). They throw an
  `UnsupportedError`; the condition was left out before. Put the value into the
  row, or use `update()`.
- **Read a model with its key to write it** (`git grep -n "select(\["`). `save()`
  with a change, `delete()`, `forceDelete()`, `restore()`, `refresh()`, `fresh()`
  and `increment()` throw a `MissingAttributeException` when the `select` left the
  key out. They reached no row before, or the row of a key you set on the model.

### 1.32: what gives another result, without an error

- **JSON of a model on SQLite, MySQL and MariaDB: its timestamps are ISO 8601**,
  also without a cast. If a client parses `2024-01-02 10:20:30`, change it, or give
  the columns `Cast.dateTimeFormat('Y-m-d H:i:s')`.
- **`validated()`: name every key you read of an array**
  (`git grep -nE "['|](array|list|map)\b|Rules\.(array|list|map)\("`). An `array`, `list`
  or `map` with rules below it comes with the keys that have rules, as in Laravel
  since 9: `'user': 'array', 'user.name': 'string'` gives `user` with `name` alone.
  To be given the whole array, call `Validator.includeUnvalidatedArrayKeys()` in
  the `boot` of a provider. When none of the named keys was sent, the parent is not
  there either, and `data.map('user')` throws: add `required` to one of the keys,
  or ask `data.has('user')` first.
- **Validation refuses a few values it let through**: a day that does not exist
  (`2025-02-29`), a number over a bound only in a digit that a double does not
  hold (`1.0000000000000001` with `max:1`), and, where several keys reach one field
  (`items.*.qty` and `items.0.qty`), what their rules refuse together: `numeric`
  under one key now counts for `max:5` under the other.
- **A `relatedKey` that is not the primary key: check the pivot table**
  (`git grep -n "relatedKey:"`). `attach`, `detach`, `sync` and `toggle` take that
  column of the models you give them, as in Laravel; they took the primary key.
  Rows attached with models before hold the primary key: correct them.
- **Finish a subquery before you give it to another query**
  (`whereIn`, `whereExists`, `joinSub`, `fromSub`, `selectSub`, `union`). A
  condition added to it afterwards no longer reaches the outer query, nor does one
  added to a builder after its `get()`, `insert()` or `lazy()` was called.
- **`relatedQuery` on a model without a key finds nothing**
  (`git grep -n "relatedQuery"`). It found the rows whose foreign key is `NULL`. To
  list those, ask for them: `Category.query().whereNull('parent_id')`.
- **Check a `firstOrCreate` after an `orWhere`**, also `firstOrNew`,
  `createOrFirst`, `updateOrCreate` and `updateOrInsert`
  (`git grep -nE "(updateOrInsert|firstOrNew|firstOrCreate|createOrFirst|updateOrCreate)\("`).
  They look for a row that meets the conditions and the attributes; before, one
  that met the first condition alone was enough. To keep that, find the row with
  `first()` and write it yourself.
- **SQLite: `whereJsonContains` compares as the other databases do**
  (`git grep -n "whereJsonContains("`). A plain value is looked for in a list, or as
  the whole JSON value, no longer among the values of an object, and `1` is not
  `true`. Name the key: `where('settings->theme', 'dark')`. With `not: true` the rows
  where the column or the path is `NULL` are left out: to keep them, group it with
  `orWhereNull`.
- **`Cache.flush()` and `cache:clear` keep the locks** where locks and values share
  one Redis database. To release them, use `Cache.flushLocks()` or
  `cache:clear --locks`.
- **`mailPanel` shows HTML as text**, also a `mailButton` given to it
  (`git grep -n "mailPanel("`). Write `<x-mail::panel>…</x-mail::panel>` around it.
- **`daravel_teorion`: list every column a client may read** in
  `allowedWithColumns`. `?withs[]=author` now returns only the columns listed for
  `author`; without an entry it returns all, as before. Write plain names: a
  relation whose entry has only names such as `users.name` is not loaded, and is
  refused in strict mode.
- **The log viewer searches the entry as it is shown**, on the page and in
  `/log-viewer/api/entries` and `/api/tail`. A masked value is no longer found.
- **`latestOfMany`, `oldestOfMany` and `ofMany` hold one row in every query**, a
  `delete()` too ([below](#latestofmany-holds-one-row-in-every-query)).
- **PostgreSQL: correct stored dates** in arrays and text columns
  ([below](#postgresql-dates-in-arrays-and-in-text-columns)), and write a day in a
  list as `DateTime.utc(2024, 7, 2)`.
- **PostgreSQL: check code that reads raw values**
  (`git grep -nE "UndecodedBytes|'-\.[0-9]"`). A range with the bound `infinity`
  or `-infinity` is its text, `[2024-01-01,infinity)`; `numeric[]` is a list of
  texts, `oid` and `regclass` are an `int`. None is `UndecodedBytes` any more. A
  `numeric` reads `-0.50`, not `-.50`.
- **Check the dates you compute in a zone** (`git grep -nE "nowIn\(|TZDateTime"`).
  `startOfDay`, `endOfMonth`, `addMonths` and the others like them now count in
  the zone of the date, so a total for "today" can cover other hours. Take out a
  correction of your own that moves the result by the offset. A `Cast.date` column
  stores the day in UTC, which for `Clock.nowIn('Asia/Jakarta').startOfDay` is the
  day before: use `Cast.dateIn('Asia/Jakarta')`. In `daravel_google`, an
  `EventTime` in another zone than the calendar's is now the instant it names.
- **Refuse by yourself when the store of a rate limit is down**, if you relied on
  an exception for that (`git grep -nE "tooManyAttempts|availableIn|\.remaining\("`).
  These now read what the server counts by itself meanwhile, except after an error
  that ends the transaction they are called in. To refuse, use
  `attempt` with `failClosed: true`, or a limit with `failsClosed()`
  ([Rate limiting](routing.md#rate-limiting)).
- **`COMPAT_LARAVEL_VERSION` 8 to 11: an old password counts no more**
  ([below](#beside-laravel-8-to-11-an-old-password-counts-no-more)).
- **`Process.run`, `pipe` and `pool`: send the output of a process that stays in
  the background to a file** (`git grep -nE "Process\.(run|pipe|pool)"`). They
  return a second after the command has ended and its output gone silent, and read
  no further.
- **`Str.trimChars`: name each character** (`git grep -n "trimChars("`). `'0-9'`
  is the three characters `0`, `-` and `9`, as in PHP's `trim`, not the digits.
- **S3: set `AWS_URL`** when `AWS_ENDPOINT` holds a user and a password and your
  public URLs need them. The URLs the disk makes no longer carry them.
- **A migration that writes the name of another one into the `migrations` table**:
  that one is now left out when it comes later in the same run.
- **`daravel_reverb_client`: `connectionState` is `disconnected` as soon as
  `disconnect()` is called**, not when the WebSocket has closed.

### 1.32: new names

Rename yours, or hide the package's name in the import, where `dart analyze`
reports a clash:

- `package:daravel`: `CounterForgettingCacheStore`, `CursorOrderError` and
  `MachineCacheStore`
- `package:daravel_payments`: `PaymentFound`, `PaymentLookup` and
  `PaymentPaidTwice`
- `package:daravel_session`: `AuthenticateSessionMiddleware`
- `package:daravel_teorion`: `CursorPaginationException`

`withSession()` also registers the middleware alias `auth.session`. If you have an
alias with that name (`git grep -n "auth\.session'"`), register it after
`withSession()`, or give it another name.

### Beside Laravel 8 to 11: an old password counts no more

Concerns you only when `COMPAT_LARAVEL_VERSION` is 8, 9, 10 or 11
(`git grep -n COMPAT_LARAVEL_VERSION`; look into `.env` too, which git does not
track). From 12 on, the default, both held already.

- A remember cookie made with an old password logs nobody in. Who ticked
  "remember me" on two devices and changes the password on one gets the login
  page on the other once its session is over.
- A login puts `password_hash_<guard>` into the session, as `AuthenticateSession`
  of Laravel 8 to 11 does. If a Laravel application on the same sessions runs that
  middleware and the password has changed since the login, it ends the session at
  its first request. Before, it let the user on.

There is no setting to go back.

### A new password can log the user's other devices out

Concerns you when users log in with a session, and changes nothing until you turn
it on. Today a new password ends no session: whoever holds one stays logged in
until they log out or it runs out. To end them, as Laravel's
`AuthenticateSession` does:

```dart
.withSession(authenticateSessions: true)
```

Before you do:

- Every web request with a logged-in session then reads its user. While the users
  cannot be read, it gets a `503`.
- A route that stores a new password saves the user that `guard.user()` gave it,
  or the device it runs for is logged out too
  ([After a password change](sessions.md#after-a-password-change)).
- Take `auth.session` off web routes that name it themselves: the `web` group
  has it.
- A Laravel application that shares the sessions needs
  `$middleware->authenticateSessions()` too. Set `COMPAT_LARAVEL_VERSION` here to
  its version, and to 11 when it is 12 before 12.45.

A user who changed the password since their last login then logs in once more. The
way back is to take the argument out again.

With or without it, a remember cookie made with a key that is now in
`APP_PREVIOUS_KEYS` still logs its user in. To end them all, take the old key out
of that list.

### A session guard's name cannot hold a dot

Concerns you only when `withAuth` registers a session guard with a dot in its
name, such as `my.app`: `git grep -nE "\.session(<.*>)?\(|SessionGuard(<.*>)?\("` finds
them. The boot stops with a `ConfigException` that names the guard.

Give it a name without a dot, everywhere at once. `git grep -nF "my.app"` finds
the places; look into `.env` too:

- `withAuth`, `AUTH_GUARD`, `ACTIVITY_LOGGER_AUTH_GUARD`.
- The middleware that take a guard: `auth:`, `role:`, `permission:`,
  `role_or_permission:`.
- `Auth.guard(...)`, `auth.shouldUse(...)` and every `guard:` argument, also in
  tests.
- A Laravel application that shares the sessions. With spatie/laravel-permission
  its `guard_name` columns hold the name as well. `PERMISSION_GUARD` here follows
  those rows, not the name in `withAuth`.

The users of that guard log in once more, also those with "remember me". The way
back to 1.31 is the old name.

### An `APP_KEY` of one repeated byte does not boot

Concerns you only when `APP_KEY` is a placeholder: one byte, repeated 32 times.
In base64 such a key is the same four characters over and over, as in
`base64:AAAAAAAA...` or `base64:BwcHBwcH...`. Look at the key of every
environment, in `.env`, in the settings of the container and in CI. The boot now
stops with a `ConfigException`, for `migrate` and the other commands too. Only
`APP_ENV=testing` still boots with it and logs a warning. In this order:

1. If something stored was encrypted with the placeholder (`Crypt`, encrypted
   casts), copy it from `APP_KEY` to `APP_PREVIOUS_KEYS` before you replace it.
   There it still decrypts, and each boot logs a warning. Encrypt that data
   again, then remove it. If nothing was, leave it out: while it is listed,
   cookies made with it still count, and anybody can make one with a key that is
   no secret.
2. Set a new key: `dartisan key:generate --force`, because the placeholder counts
   as a key that is set, or `dartisan key:generate --show` for a key that is not
   in `.env`. A Laravel application that shares the key needs the new one too.
3. Give a test that boots with another `APP_ENV`, or with none, another key in
   its code: `dartisan key:generate --show` prints one.

Users of a JWT guard that signs with `APP_KEY` log in once more, whatever
`APP_PREVIOUS_KEYS` holds. Without the old key in that list, so do users with a
session, and signed URLs sent before stop working.

There is no setting to go back.

### PostgreSQL: dates in arrays and in text columns

Concerns you when the application binds a `DateTime` to a `text` or `varchar`
column, or a list of them to a `timestamp[]`, `text[]` or `varchar[]`. The
upgrade notes in the changelog say how to list the columns and what each of
them holds. Correct the old rows while the application is stopped, before the
new version starts, all tables and columns in one transaction:

```sql
BEGIN;
CREATE TABLE dates_corrected_132 AS SELECT now() AS corrected_at;
UPDATE shifts SET starts = ARRAY(
  SELECT d AT TIME ZONE 'Europe/Berlin' AT TIME ZONE 'UTC'
  FROM unnest(starts) WITH ORDINALITY AS u(d, n) ORDER BY n)
WHERE array_ndims(starts) = 1;
UPDATE shifts SET notes = ARRAY(
  SELECT CASE
    WHEN d ~ '^[1-9]\d{3}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3,6}[+-]\d\d:\d\d$'
    THEN to_char(d::timestamptz AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS')
      || substring(d FROM '\.\d+') || 'Z'
    ELSE d END
  FROM unnest(notes) WITH ORDINALITY AS u(d, n) ORDER BY n)
WHERE array_ndims(notes) = 1
  AND notes::text ~ 'T\d\d:\d\d:\d\d\.\d{3,6}[+-]\d\d:\d\d';
UPDATE shifts SET note = btrim(note::text, '''')
WHERE note::text ~
  '^''\d{4,6}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3,6}Z( BC)?''$';
COMMIT;
```

- The first `UPDATE` must change a row once, and must not see one that the new
  version wrote: either would be shifted by the offset. So the script begins with
  a table of its own. It exists when the script is run again, which then fails
  and changes nothing. Drop the table when the upgrade is behind you.
- `starts` is a `timestamp[]` of a process that did not run in UTC: put its own
  zone in place of `Europe/Berlin`, and repeat the statement for each such
  column. Leave it out for a process in UTC, and leave out the rows whose list
  was in UTC already. An old value does not say how it was written: compare a row
  with a time you know, such as its `created_at`. The hour that comes twice in
  autumn is taken as the second one, since the old value does not tell the two
  apart.
- `notes` is a `text[]` or `varchar[]`, `note` a text column: again one statement
  for each. They find a date by the form in which the old version wrote it. In a
  list that is ISO 8601 with an offset, so a text of your own in that very form
  becomes the same time in UTC too. A year before 1000 or after 9999 in a list
  is left as it is.
- A `date[]` keeps the day it has. A date that your own SQL put into JSON or into
  a longer text (`jsonb_build_object('at', ?::text)`) keeps its quotes: correct it
  at its place.

### `latestOfMany` holds one row, in every query

Concerns you when a model has such a relation:
`git grep -nE "(latest|oldest)OfMany|\.ofMany\("`.

Eager loading always gave one row. The relation query did not: it read, updated
and deleted all rows of the parent, in order. Now it holds the picked row alone,
as in Laravel, and so do `whereHas`, `withCount` and the other aggregates:

- `user.relatedQuery<Order>('latestOrder').delete()` deletes one order, where it
  deleted them all.
- A condition you add filters the picked row. `.where('status', 'paid')` finds
  nothing when the latest order is not paid; before, `first()` gave the latest
  paid order. To keep that, ask the `HasMany` relation:
  `user.relatedQuery<Order>('orders').where('status', 'paid').orderBy('id', 'desc').first()`.

See [More on relations](orm.md#more-on-relations).

### Back to 1.31

Your code goes back together with the packages, since code that uses something
new, such as `authenticateSessions:`, does not compile with 1.31.

- **On the server**, point `current` at the previous release and restart the
  server, the workers and the scheduler ([Deployment](deployment.md#vps-with-systemd-and-caddy)).
- **In the project**, put back the revision from before the upgrade, with its
  `pubspec.yaml` and `pubspec.lock`, and run `dart pub get --enforce-lockfile`. A
  bundle built with 1.32 must not be deployed any more: build again.

1.32 has no migration of its own, so there is none to roll back. Sessions,
remember cookies, queued jobs, values in the cache table, signed links and
maintenance mode kept in a file (`APP_MAINTENANCE_DRIVER=file`, the default) that
1.32 made go on working with 1.31. These do not go back by themselves:

- **`.env`.** If you have set a new `APP_KEY`, keep it, with
  `APP_PREVIOUS_KEYS`: with the old key back, whoever has logged in since logs in
  once more. A session guard you renamed gets its old name back there too.
- **Payments.** Run `dartisan payment:check --starting` before you go back; it
  looks at payments begun more than 15 minutes ago. 1.31 does not go on with a
  payment that 1.32 began: a second `Payment.checkout` for that order asks the
  gateway and then fails with a `UniqueConstraintViolationException`. Take the
  command out of a crontab, as 1.31 does not know `--starting`.
- **PostgreSQL dates.** 1.31 writes them in the old form again, so
  `where('note', date)` does not find a row that the script corrected or that 1.32
  wrote. When you upgrade again, correct only the rows that 1.31 has written since:
  the statement for a `timestamp[]` would shift the others a second time.
- **JSON of a model.** Its timestamps are `2024-01-02 10:20:30` again on SQLite,
  MySQL and MariaDB. Let your clients read both forms before you upgrade.

While servers of both versions run, as in a rolling deploy:

- **Turn on `authenticateSessions` once all of them run 1.32.** A password changed
  on a 1.31 server otherwise ends the user's session on that device too, at its
  next request to a 1.32 server.
- **Do not let both write PostgreSQL dates** in arrays or text columns: each finds
  only the text that it writes itself. Stop the application for that upgrade.
- **Redis, with locks and values in one database:** `Cache.flush()` on a 1.31
  server releases the locks of 1.32 too, and 1.31 does not release a lock that 1.32
  took for an owner that is a number or JSON. It ends with its time.

## Upgrading to 1.31

This part is for an application that runs on Daravel 1.30.x, whether it
stops at 1.31 or goes on to 1.32. It says what you have to do, the changes
that reach the most applications first. Each item says how to find out
whether it concerns you, what changes, and the way back; the item numbers
in it are its own. An application still on 1.29 does
[Upgrading to 1.30](#upgrading-to-130) below first.

### Before you deploy 1.31

1. Read [Writes with a limit, an offset or a
   join](#writes-with-a-limit-an-offset-or-a-join). Until now they wrote more
   rows than the query describes, so this one is about data you may have
   lost already.
2. Read [Check your policies](#check-your-policies). The upgrade does not
   change them, and it is the one point here about who may see your data.
3. If Redis holds your cache, sessions or queue, or if an alert counts
   `500` answers, read [When Redis is down](#when-redis-is-down).
4. Upgrade, and let the tools find what they can:

   ```bash
   dartisan self-update     # a dartisan of 1.30 does not know what 1.31 removed
   dartisan upgrade         # moves the packages, names the files that use it
   dart fix --apply
   dart analyze
   dart test
   ```

5. Go through the numbered items below. These reach a production server without
   a change to your code:
   - `migrate` takes a lock on a database connection of its own (item 1).
   - A model gives out copies of its lists, maps and bytes, and a value that
     only looks different is no longer a change (item 2).
   - A transaction that returns before a nested one has ended rolls back
     (item 3).
   - A queued job that runs past its timeout is stopped at its next query,
     lock, dispatch or HTTP call (item 4).
   - In a rolling deploy, what dispatches unique jobs goes first (item 5).
   - The session cookie is `Secure` when `APP_URL` is `https` (item 6).
   - A small machine can start fewer HTTP isolates, and shutdown hooks run
     in another order (item 7).
   - With `APP_PROCESSES` above 1, a server whose rate limits or unique locks
     are in `array` does not start (item 7).
   - `paginate()` tells another total for a grouped query (item 8).
   - On SQLite, a migration that creates a trigger again after changing its
     table can fail, and so can one on PostgreSQL that replaces the `CHECK`
     of an `enumeration` by hand (item 9).
   - A JWT written in an unusual form is refused (item 12).

What the tools find, so that you need not search for it:

| Command | Finds |
| :-- | :-- |
| `dart fix --apply` | repairs `AuthManager(onWarning:)` and `mcpRefusedCommands` (item 14) |
| `dartisan upgrade` | names each Dart file with something 1.31 removed (item 14), and an old Flutter client (item 11) |
| `dart analyze` | the rest of item 14, the name clashes of item 15, a `shutdown` of your own in a provider (item 7); once generated again, the fields a Flutter client must pass (item 11) and the timestamps that became a `DateTime` (item 10) |
| `dartisan lint` | a nested transaction that is not awaited (item 3) |
| `dartisan model:sync --check` | the models whose timestamps change their type (item 10) |
| `dartisan migrate` | says before it changes anything that a pooler or a SQLite lock file is in the way (item 1), and names the trigger, index or view that stops a change (item 9) |
| `dartisan doctor` | the number of isolates and its reason (item 7); the settings with which a server does not start (items 7 and 10); with `--production` a session cookie that is not `Secure` on `https` (item 6) |

No tool finds the others: the writes with a limit, an offset or a join, and
items 2, 4, 5, 8, 12 and 13, need their searches.

The way back to 1.30 is the old `pubspec.yaml` and `pubspec.lock` from git,
then `dart pub get`. Do not write `^1.30.0` for it, which allows 1.31 too.
1.31 brings no migration of its own. If you use unique jobs, read item 5
before you go back.

### Writes with a limit, an offset or a join

Affected: code that calls `update`, `increment`, `decrement` or `delete` on
a query with a limit, an offset or a join, on `DB.table(...)`, a model
(`restore` and `forceDelete` too) or a relation. In every release until now
such a write held only the `where` conditions, and dropped the rest without
a word. This deleted every pending row, not ten:

```dart
await DB.table('jobs').where('status', 'pending').orderBy('id').limit(10).delete();
```

Find the queries, and look for a chain that ends in one of those writes:

```bash
git grep -nE '\.(limit|take|offset|skip|forPage)\(|[jJ]oin(Sub)?\(($|.?[A-Za-z_])' -- '*.dart'
```

**Check what each of them did to your data**: the upgrade brings no row back.
From 1.31 on the write reaches only the rows that `get()` would return. Code
that relied on the old reach now leaves rows alone: take the limit or the
join out where you meant them all.

What a statement cannot honour throws an `UnsupportedError`, and nothing is
written:

- everywhere `groupBy`, `having`, `union`, `fromSub`, `distinct` with a limit
  or an offset, a row lock with a join, and over a join a value for a column
  of another table;
- on MySQL and MariaDB `offset`, a limit with a join, and a limit with an
  order by a selected alias;
- on PostgreSQL `rightJoin`.

Read the keys first there (`pluck('id')`), and write with
`whereIn('id', keys)`. Two more things to know:

- On PostgreSQL a `delete` with a limit, an offset or a join locks its rows
  first, so the database user needs the `UPDATE` privilege on the table too.
- `delete(id)` after an `orWhere` deletes that row alone, if it matches. It
  deleted the other rows of the first condition as well.

No setting brings the old statements back. The whole list is in
[Updating or deleting some of the
rows](database.md#updating-or-deleting-some-of-the-rows).

### Check your policies

Affected: an application with a policy that `dartisan make:policy --model`
wrote before 1.31, also through `make:model --policy` or `--all`. That
policy let everybody, guests included, `viewAny` and `view`, and let every
signed-in user `create`. Only `update` and `delete` were refused until you
wrote a rule. From 1.31 on the command writes a policy that refuses all
five, as Laravel's does, but **the policies you have stay as they are**.

Find them, and read each answer:

```bash
git grep -nE -A1 '(viewAny|view|create)\(Authenticatable\?' -- '*.dart'
```

`=> true` and `=> user != null` are what the command wrote. Keep them where
you mean them (a public catalogue), and write your rule elsewhere, such as
`=> user is User && user.isEditor`. Three more things to know:

- A policy only counts where something asks it: `Mw.can(...)` or
  `can:update,post` on a route, `Gate.allows`, `Gate.authorize`. A route
  that asks nobody is open to whoever reaches it, whatever the policy says.
- A stub you published (`stub:publish`) is still used: change
  `policy.model` there too, or the next policy is open again.
- The `UserPolicy` of a new project lets everybody `view` a user, also in
  1.31. No route of the new project asks it; one you added may.

### When Redis is down

Affected: an application with `daravel_redis`, and every alert, dashboard
or client that counts `500` answers. While Redis cannot be reached, or
answers that it cannot serve (it is loading its data, is a replica, or its
cluster is down), an application answers like this:

| What the request does | 1.30 | 1.31 |
| :-- | :-- | :-- |
| reads with `Cache.get` | served, as a miss | the same |
| `Cache.remember`, `rememberForever`, `flexible` | `500` | served; the value is computed again each time, once at a time per isolate |
| `Cache.put`, a lock, a pushed job, and does not catch the error | `500` | `503` with `Retry-After` |
| asks who is logged in through a session kept in Redis, logs out or changes the session | `503` (`419` for a `POST` behind the CSRF check), and everybody is still signed in afterwards | `503`, for the `POST` too |
| only reads such a session | as if it were empty | `503` |
| has a remember cookie, or logs in and Redis takes the new session | known by the cookie, logged in | the same |
| logs in that way and then logs out in the same request | logged out | `503`, and the new login stands |
| a page of the `web` group that never touches its session | served to a visitor with a session cookie, `500` to one without | served |
| carries a JWT whose denylist is in Redis | `503` | the same |
| arrives while the site is `down`, kept with `APP_MAINTENANCE_DRIVER=cache` | served, as if the site were up | the maintenance page; a server that starts during the outage answers `503` on every route, also when the site is up |
| `/up/ready`, Redis only a cache or a queue | `503` on every instance | `200` with `"status": "degraded"`, once Redis was reached since the start |
| `/up/ready`, sessions or a JWT denylist in Redis | `503` | the same |

The `503` of this table is the default answer. A renderer of your own comes first:
with an `e.render<Object>` that answers `500` to all it does not know, a `Cache.put`
without Redis and a full pool stay a `500`
(`git grep -nE "render<(Object|Exception|HttpException)>"`).
[An error page of your own](responses.md#an-error-page-of-your-own) shows one that
tells them apart.

A full database pool (`PoolExhaustedException`) is a `503` with
`Retry-After` too, where it was a `500`, with or without Redis. The
dashboards, `daravel_mcp` and `daravel_teobiefy` answer `503` where they
answered `403`, `404`, `406`, `409` or `500` during an outage.

What to do:

- **Alerts on `500`** no longer see a Redis that is down or a full pool.
  Count `503` as well, in `http_requests_total{status}` or at the proxy.
- **Alerts on `/up/ready`** no longer see a Redis that is only a cache or a
  queue. Watch the new metric `health_check_up{check="redis"}`, which is `0`
  then, or the log line `Readiness check [redis] failed`. The same goes for
  `check="cache"` where you use `CacheHealthCheck` with such a store.
- **Alerts on the number of log lines** see fewer: such an error is logged
  once a second at most, with the number of the others as `suppressed`.
- **Your database** gets the load of `Cache.remember` while Redis is down.
- **`throttle`** counts on each server by itself (in each process with
  `APP_PROCESSES` above 1) while its store cannot count, so a client over its
  limit gets its `429` during the outage too. `gcra()` and `slidingWindow()`
  limits are counted in fixed windows meanwhile.
- **Clients** should repeat a `503` after its `Retry-After`, 1 to 3 seconds.
  That is safe for a request that only reads. One that writes may have
  written before Redis failed (an order is saved, then its job cannot be
  pushed), so repeat it only on a route with `.idempotent()`. Send the same
  `Idempotency-Key` with it. An answer with `Idempotency-Replayed` is the
  outcome of the first try, a failure too (`ApiException.replayed` in the
  generated Flutter client): another try needs a new key. A client of
  `daravel_teobiefy` seals the body anew for each try.
- A **session handler or cache store of your own** gives the same answers
  only when it throws what the framework expects: a
  `ServiceUnavailableHttpException` from the handler's `read` and `write`, a
  `CacheUnreachableException` from the store.
- **Code that catches the cache's error** around `session.invalidate()`,
  `session.regenerate(destroy: true)`, a `CacheSessionHandler` or
  `TeobiefySessions` gets a `ServiceUnavailableHttpException` now, with that
  error as its `cause`.

The way back, where you need it:

- `REDIS_HEALTH_CRITICAL=true` fails `/up/ready` while Redis is down, as 1.30
  did.
- `request.session.isUnavailable` tells a page that its session cannot be
  read, so that it can show what a guest sees instead of the `503`.
- Renderers bring the `500` back for the errors of the cache and the pool.
  Put them into the `withExceptions` that `bootstrap/app.dart` has; a second
  one would replace it:

```dart
.withExceptions((e) {
  Response failed(Object error, Request request) =>
      Response.json({'message': 'Server Error'}, status: 500);
  e.render<PoolExhaustedException>(failed);
  e.render<CacheUnreachableException>(failed);
})
```

### 1. `migrate` holds a lock of the database

Affected: every application that migrates. `migrate`, `migrate:rollback`,
`migrate:reset` and `migrate:fresh` now hold a lock from beginning to end,
so that two releases that start at once do not run the same migration
twice. The second one waits up to 60 seconds, then fails with exit code 1
and has changed nothing. In most applications nothing else shows. Find out
by running `dartisan migrate` once where you deploy, also when there is
nothing to migrate. What to look at:

- **One more connection.** The lock has a connection of its own, on top of
  `DB_POOL_SIZE`. A database user limited to a single connection cannot
  migrate.
- **PgBouncer** has to give two server connections to each release that
  migrates, and one to each that waits (two in session mode). With `default_pool_size=1` `migrate`
  fails with a `MigrationLockException` that says so.
- **SQLite** gets an empty file beside the database,
  `database.sqlite-migrate`, which stays there. The user that migrates must
  be able to write it. The `.gitignore` of `dartisan new` covers it
  (`*.sqlite-*`); add a line when your file has another extension.
- **Long migrations.** Set `DB_MIGRATION_LOCK_TIMEOUT` to more seconds than
  your longest migration takes, when several releases can start at once.
- **A cluster that refuses `GET_LOCK`** (Percona XtraDB Cluster in
  `ENFORCING` mode) needs the way back.

The way back: `DB_MIGRATION_LOCK_TIMEOUT=off` migrates without a lock, as
1.30 did ([Database](database.md#migrations)). A default connection that you
add in code (`withDatabaseConnection`) does not read the variable: give it
`options: {'migration_lock_timeout': 'off'}`, or the number of seconds.

### 2. Models: what counts as a change

Affected: code that asks a model what changed, and code that edits a list,
a map or bytes in place. The state of a model now follows Laravel's.

```bash
git grep -nE '(getChanges|wasChanged|getDirty|isDirty|isClean|replicate|(in|de)crement)\(|\.original\b' -- '*.dart'
git grep -nE 'Cast\.(json|custom|vector)|attributes: *\{|ModelObserver<|table\.(jsonb?|binary)\(' -- '*.dart'
```

The first search finds the code that asks. The second finds the observers,
and the attributes that can hold a list, a map or bytes: look at what your
code does with those.

- **A list, map or bytes read from a model is a copy.** An edit in place is
  lost unless you set it back:

  ```dart
  post.setAttr('tags', [...post.getAttr<List<Object?>>('tags'), 'new']);
  ```

  Write the type you read it by elsewhere, such as `List<String>` for a
  `text[]` of PostgreSQL. Each read copies the whole value, so read a large
  one once, before a loop.
- **In `created`, `updated` and `saved` observers** `isDirty()` is true for
  what the save wrote, where it was false. In `saved` it tells whether this
  save wrote anything; `wasChanged()` there can speak of the save before.
- **After an insert** `getChanges()` is empty and `wasChanged()` is false.
  Read `attributes`, and ask `wasRecentlyCreated`. An insert after a
  `delete()` stamps `created_at` again.
- **After a `save()` that wrote nothing** `getChanges()` still holds the
  changes of the save before. Ask `isDirty()` before you save.
- **A value in another form is no change**: `'5'` for `5`, `1` for `true` on
  a boolean, the same moment as text and as a `DateTime`. `save()` then
  writes nothing and does not touch `updated_at`.
- **`created_at` or `updated_at` set to `null`** is stored as `NULL` on
  insert. Leave it unset to have it filled in.
- **`replicate()`** copies the loaded relations as well, and `deleted_at` on
  a model without soft deletes: `replicate(except: ['deleted_at'])`.
- **An `updating` observer that puts every change back** leaves nothing to
  write: `updated_at` stays and `updated` does not fire. Call `touch()`.
- **In `original`, `getDirty()` and `getChanges()`** a map is a
  `Map<String, dynamic>` and a list of maps a `List<Object?>`. A cast to a
  narrower type throws; read the value with `getAttr`.
- **`increment()` or `decrement()` on an unsaved model without a key** throws
  a `StateError`. Save it first.
- **A value set before `increment()` or `decrement()` of the same column**,
  and not saved, is written by the next `save()`, over the counter in the
  row. Drop the assignment, or `refresh()` first, when you only mean the
  increment.

There is no setting that brings the old behaviour back. The differences
from Laravel that remain are in [Models](orm.md).

### 3. A nested transaction must be awaited

Affected: code that starts a
`DB.transaction` inside another one and does not wait for it.

```bash
dartisan lint
git grep -nE 'eagerError: true|\.ignore\(\)|unawaited\(' -- '*.dart'
```

`dartisan lint` reports a query or `DB.transaction` that is a statement of
its own (`unawaited_in_db_transaction`). A method of yours that opens the
nested transaction is found by `dart analyze` with the rule
`unawaited_futures`, which a project of `dartisan new` has on. Neither finds
a future kept in a variable. When the outer body returned first, 1.30
committed the writes of the nested one and dropped its queued jobs. 1.31
rolls everything back and throws a `StateError` that names the open
savepoint. Await every nested call. There is no way back: the old outcome was
half a transaction.

### 4. A queued job past its timeout is stopped

Affected: an application whose jobs sometimes run longer than their
`timeout` (one minute when a job does not set it).

```sql
SELECT COUNT(*) FROM failed_jobs WHERE exception LIKE '%has timed out%';
```

A job that timed out and succeeded at a later try is not in that table;
search the log for the same words. In 1.30 such a job lost its transaction,
but a query outside one still wrote, beside the next attempt. Now its next
query, `Cache.lock`, `Http` request or dispatch throws an
`OperationCancelledException`. The query it is in is stopped, and so is its
`Http` request, which the other side may have received already.

- Give a job that needs longer a longer `timeout`.
- Wrap clean-up that must still run after the timeout:
  `await CancellationToken.uncancellable(() => row.delete());`
- On MySQL and MariaDB the query is stopped over a second connection
  (`KILL QUERY`): leave the server room for one more.
- An MCP tool call that the client cancelled is stopped in the same way.

There is no setting that lets such a job write on. For web requests nothing
changes unless you ask for it (`HTTP_CANCEL_ON_TIMEOUT=enforce`), but one
that runs past its timeout now leaves two warnings in the log. The variable
takes `observe` (the default) and `enforce`; any other value stops the boot.

A payment that `Payment.checkout` starts inside a `DB.transaction` is on its
way at the gateway when the transaction is given up. 1.31 records it after
the rollback and logs a warning, but your order is not there. Start the
payment after the transaction that saves the order
([Payments](payments.md#taking-a-payment)).

### 5. Unique jobs in a rolling deploy

Affected: an application that deploys while the old version still runs, and
has unique or debounced jobs or uses `WithoutOverlapping`.

```bash
git grep -nE 'uniqueId|debounceId|debounceFor|WithoutOverlapping|QueueLockKeys' -- '*.dart'
```

1.28 to 1.30 took each lock under two names, the one of 1.27 and Laravel's.
1.31 takes Laravel's only.

- **From 1.28, 1.29 or 1.30**: upgrade what dispatches jobs (web servers,
  the scheduler) before the workers. Otherwise an old instance can skip a
  dispatch of a unique job for up to an hour.
- **From 1.27 or earlier**: deploy a release from 1.28 to 1.30 first and let
  every job of the old version finish, delayed and retried ones too; or stop
  the old dispatchers and workers and drain the queue before the deploy.
  Otherwise a unique job can run twice.
- **After going back to 1.30** the same hour applies: dispatch what must not
  be missed once more after it, or free the lock first, in the store of
  `QUEUE_UNIQUE_LOCK_STORE`:
  `Cache.store('database').lock('unique:<jobName>:<uniqueId>').forceRelease()`.

### 6. The session cookie is `Secure` on `https`

Affected: an application with `daravel_session` that does not set
`SESSION_SECURE_COOKIE` and whose `APP_URL` starts with `https://`. Look at
the environment of the server, not only at `.env`:

```bash
grep -E '^(APP_URL|SESSION_SECURE_COOKIE)=' .env
```

The session, `XSRF-TOKEN` and remember-me cookies are now `Secure`, so a
browser drops them on a page it opened over plain `http`: every request then
starts a new session and forms answer `419`. A site behind a proxy that ends
TLS is not affected, because the browser is on `https` there. Serve the site
over `https`, or correct `APP_URL`. The way back is
`SESSION_SECURE_COOKIE=false`; `null` now means "not set".

`dartisan install session` wrote exactly that line to `.env` until now, and
it still counts. In production on `https`, remove it.

### 7. How a server starts and stops

**The number of isolates.** Affected: a Linux server without `APP_ISOLATES`,
or with `auto`, that has less than about 2 GiB of memory, or runs in a
container on a cgroup v1 host. `auto` now counts the memory of the machine
too: a virtual machine with 8 processors and 1 GiB starts three isolates,
where it started seven. `dartisan doctor` prints the number and the reason,
and the server logs the same line. The way back is a number:
`APP_ISOLATES=8`.

**A crash loop.** Affected: a server with `APP_PROCESSES` above 1. It stops
with exit code 1 at the fifth unexpected exit within a minute, counted over
all its processes, where it stopped at the sixth. With five processes or
more, one failure that ends them all is enough. While another process still
serves, the server stays up as in 1.30, logs an error and starts the one that
exits again. A `ProcessSupervisor(maxCrashesPerMinute: N)` of your own counts
to N, not N + 1. Run the server under something that starts it again: systemd, or a
container with a restart policy.

**Stores that the processes do not share.** Affected: a server with
`APP_PROCESSES` above 1 and `CACHE_LIMITER=array` or
`QUEUE_UNIQUE_LOCK_STORE=array`. It does not start: `array` is the `memory`
store by its other name, which 1.30 refused already, and each process counted
and locked for itself.

```bash
git grep -nE '(CACHE_LIMITER|QUEUE_UNIQUE_LOCK_STORE)(=|: *).?array'
```

Look in the environment of the server too, since git does not track its
`.env`. Name `database` or `redis`. The way back is
`APP_PROCESSES_ALLOW_UNSHARED_STATE=true`, and each process then counts and
locks for itself again.

**What runs at a stop.** Affected: code with a `withShutdown` hook, or a
service provider with a method named `shutdown`.

```bash
git grep -nE 'withShutdown|implements ServiceProvider|\bshutdown\(|ProcessSupervisor\(' -- '*.dart'
```

- Hooks run in the reverse order of their registration, and before the
  framework closes its mail, HTTP and broadcasting clients. Give a hook that
  closes a client which others use `phase: ShutdownPhase.close`.
- Hooks also run when the boot fails, so a hook must cope with what was
  never made: `(c) async => c.resolved<SearchClient>()?.close()`.
- `ServiceProvider` has a method `shutdown(Container)`, which the framework
  calls. A method of yours with that name and another signature no longer
  compiles: rename it. A class that says `implements ServiceProvider` has to
  add the method, or say `extends`.
- An application is released once. After `shutdown()`, or after a `serve()`
  that failed, build a new one instead of using it again.
- `await app.shutdown()` while the application serves waits until everything
  is released. A loop that a provider's `shutdown()` waits for must not await
  it: each would wait for the other.
- After a signal the process ends, also when a timer or a hook of yours is
  still running: hooks, providers and what `main` does after the server have
  `SHUTDOWN_TIMEOUT` and two seconds together (32 by default). Raise it when
  yours need longer.

There is no setting for the old order. The new one is in
[Architecture](architecture.md).

### 8. The total of a grouped query

Affected: code that calls `paginate()`, `count()`, `sum()`, `avg()`, `min()`
or `max()` on a query with `groupBy`, `having` or a union.

```bash
git grep -nE 'groupBy\(|having(Raw)?\(|\.union(All)?\(' -- '*.dart'
```

- **`paginate()`** tells the number of rows the query returns, as Laravel
  does. For a grouped query it told the size of the first group, so `total`,
  `last_page` and `links` change and missing pages appear. Remove a total
  that you corrected yourself.
- **`count()`, `sum()` and the others with `having` or a union** read the
  rows of the query, with the columns it selects, its `limit` included.
  `sum('orders.amount')` fails there: select what is summed,
  `selectRaw('user_id, SUM(amount) AS amount')`, and then `sum('amount')`.
  With `groupBy` alone they still give the value of the first group.
- **MySQL and MariaDB** refuse to count such a query when it selects two
  columns of one name, such as `posts.id` and `users.id` (error 1060). Give
  one of them an alias.

No setting brings the old totals back.

### 9. Changing a column on SQLite and PostgreSQL

Affected: migrations for PostgreSQL that change an `enumeration` column, or a
`string` column with a `CHECK` of your own, and migrations for SQLite that
change a column, or add or drop a unique column or a foreign key. Tests that
migrate a database from nothing run your old migrations too, so run
`dart test` before you search.

```bash
git grep -nEi 'create trigger|Schema\.(create|table)\(|\.change\(\)|\.unique\(\)|storedAs|foreign|constrained|drop(Column|SoftDeletes|Timestamps)\(|_check\b|add check' -- '*.dart'
```

#### PostgreSQL

`enumeration(...).change()` now puts the new list of values into force, and
`change()` to another type drops the list. Up to 1.30 the constraint
`<table>_<column>_check` stayed as it was, and a new value was refused at the
first write. A constraint under another name, or that says more than a list
of values, stays.

- **A list of your own without a name** on a `string` column
  (`ADD CHECK (kind IN ('x', 'y'))`) looks the same as Daravel's, and any
  `change()` of that column to a type other than `enumeration` now drops it.
  `migrate` then prints the constraint and the statement that puts it back.
  To keep the list, give the constraint a name of its own, not
  `<table>_<column>_check`, in a **new** migration, dated before the one that
  changes the column:

  ```sql
  ALTER TABLE posts RENAME CONSTRAINT posts_kind_check TO posts_kind_known;
  ```

  When the change has already run, date the new migration right after it. The
  list may be gone there or not (1.30 kept it), so write both:

  ```sql
  ALTER TABLE posts DROP CONSTRAINT IF EXISTS posts_kind_check,
    ADD CONSTRAINT posts_kind_known CHECK (kind IN ('x', 'y'));
  ```

  Editing a migration that production has run helps new databases only:
  production keeps the list without a name, and the next `change()` drops it.
- **A migration that repairs this itself after `change()`** can fail when it
  runs on a new database. After a change to `string` the constraint is gone:
  write `DROP CONSTRAINT IF EXISTS`. After a change of the list it is there
  already: write `DROP CONSTRAINT IF EXISTS` before your `ADD CONSTRAINT`, or
  remove both.
- **A list that leaves out a value some row has** fails with `23514` and
  changes nothing about the constraint. Correct the rows first.
- **A database that 1.30 or an earlier version migrated** keeps its old list,
  and one migrated from nothing has the new one. This shows what is in force:

  ```sql
  SELECT conrelid::regclass, conname, pg_get_constraintdef(oid)
  FROM pg_constraint WHERE contype = 'c';
  ```

#### SQLite

A line under a `Schema.create` does not concern you: what is made with its
table needs no rebuild. Under a `Schema.table`, `unique()` on a column, a
foreign key that is added or dropped, `change()` and `storedAs()` rebuild the
table; `foreignId()` without `constrained()` does not. SQLite cannot make
such a change in place, so Daravel writes the table again. 1.31 keeps what
this used to lose: triggers, `CHECK`s and the `WHERE` of an index.

- **A migration that creates a trigger again** after such a change fails with
  "trigger already exists". Remove that statement, or put
  `DROP TRIGGER IF EXISTS` before it.
- **Dropping a column that a trigger, a view, or the `WHERE` or expression of
  an index reads** fails and names the object. Drop that object before the
  change and create it again after it. A column of a composite primary key
  cannot be dropped.
- **A table that 1.30 or an earlier version rebuilt** has lost those parts,
  and the upgrade does not bring them back. Compare `sqlite_master` with your
  migrations. A database migrated from nothing has them again, so a test that
  inserts a value outside an `enumeration` can fail now.

There is no way back in a setting.

### 10. Tests, CI and scripts

- **Tests that count queries.** The first page of `paginate()` runs no
  `COUNT(*)` when it is not full, and runs its `SELECT` first when it is.
  The JSON is the same. Correct the number or the order in a test that
  checks it, and in a fake database driver that answers in order:

  ```bash
  git grep -nE 'withQueryCount|captureQueries|DB\.listen' -- '*.dart'
  ```

- **Tests of `Cache.remember` with callers at the same moment.** Inside a
  `DB.transaction` each caller now computes a missing value for itself, and a
  test of `refreshDatabase` is a transaction as a whole: it sees one
  computation for each caller. In the application, ask for an expensive value
  before the transaction.
  `git grep -nE 'remember(Forever)?(<.*>)?\(' -- '*.dart'` finds the calls.
- **`model:sync`** exits with 1 when the table of a model does not exist,
  also with `--check`. It exited with 0 and had compared nothing. A CI job
  that runs it has to `migrate` first. On SQLite, MySQL and MariaDB it also
  writes `DateTime?` where it wrote `String?` for a `created_at`,
  `updated_at` or `deleted_at` without a cast, and `--check` reports such a
  model until you run `model:sync` and correct the code that used the text.
- **`dartisan doctor`** exits with 1 for more settings, all of them settings
  with which `serve` does not start. A pipeline that runs it can fail where it
  passed:
  - with `APP_PROCESSES` above 1, `CACHE_STORE`, `CACHE_LIMITER` (`process`
    when it is not set) or `QUEUE_UNIQUE_LOCK_STORE` in a store that the
    processes do not share, now also without `--production`;
  - `DB_DATABASE=:memory:` on SQLite with `SERVER_EMBED_QUEUE` or
    `SERVER_EMBED_SCHEDULER`;
  - a name in `SERVER_EMBED_WORKERS` that the application does not register.

  On a host that only runs a queue worker or the scheduler, with the `.env` of
  the servers, set what it does not use for the command:
  `APP_PROCESSES=1 SERVER_EMBED_WORKERS= dartisan doctor`.
- **`route:explain`** exits with 2 when the application does not boot; 1
  now only means that no route answers.
- **`daragic:export`** is gone. `route:list --json`, or the tools of
  `dartisan mcp:serve`, answer the same questions. `dartisan upgrade` finds
  it in Dart files only, so look in the others too:
  `git grep -n 'daragic:export'`.
- **Commands of your own named `check` or `api:breaking`** clash with new
  ones: `dartisan` stops with `Duplicate command`. Rename yours in
  `bootstrap/commands.dart`.
- **Log lines `Database connection [...] opened.`** need
  `DB_LOG_CONNECTIONS=true`.

### 11. A Flutter client that is generated again

Affected: an application with a client from `dartisan client:flutter`.
Nothing changes until you generate it again. Then:

- `Page` is gone; write `ApiPage`.
- A field that the server already required is now required in the client
  too: a parent whose child is required, and fields with `present`,
  `accepted` or `declined`. Code that left one out got a `422`, and now does
  not compile until it passes it. A field that a rule frees some requests
  from (`exclude_if`, `Rules.when`) has become optional, and nullable.
- The package needs `http` 1.5.0 or later. The command keeps your
  `pubspec.yaml` and says when to raise it.
- A class of yours that overrides `DaravelClient.send` or `download` has to
  accept `idempotencyKey` and `retry`.

A committed `openapi.json` changes in the same way with the next
`openapi:generate`, and so do the input schemas of MCP tools; no request is
answered differently. `dartisan api:breaking --against=<ref>` lists the
differences. The way back is to keep the client you have.

### 12. JWTs from another issuer

Affected: an application whose JWTs are not all signed by Daravel,
tymon/jwt-auth or firebase/php-jwt, one that issues tokens with
`'exp': null`, and one that has its own `JwtDenylist`.

```bash
git grep -nE "JwtCodec|JwtDenylist|'(exp|nbf|iat)': null" -- '*.dart'
```

The search does not see an issuer that you accept through `JWT_SECRET` or
`JWT_PUBLIC_KEY` alone: ask who else signs with that key. Take one token of
each issuer and verify it with 1.31. Now refused, where they were accepted:

- base64 with `=`, `+` or `/` in place of base64url without padding;
- an `alg` in another case (`hs256`);
- `exp`, `nbf` or `iat` that is `null`;
- a `crit` header, or a `b64` header other than `true`;
- with an `audience`, an `aud` list that holds something other than text.

There is no setting that accepts them: have the issuer write standard
tokens. For one of your own without an end, sign it with `JwtCodec.sign` and
leave `exp` out. A `JwtDenylist` of your own gets `9999-12-31T23:59:59Z` as
`expiresAt` for a token without `exp`, so its column must hold that date.

### 13. `daravel_permission`: a team must be saved

Affected: an application with roles per team that passes a team model.

```bash
git grep -nE 'team:|setPermissionsTeamId\(' -- '*.dart'
```

A team that was not saved, so without a key, throws an `ArgumentError` in
`Role.create`, `Role.findByName` and `Role.findById`, in checks such as
`hasRole(..., team:)`, and in `setPermissionsTeamId`. It counted as no team
before. Save the team first. Where you mean no team, pass `null`, and
`global: true` to `Role.create`. There is no way back in a setting.

`Role.create` and `Role.findOrCreate` throw the database's
`UniqueConstraintViolationException`, no longer `RoleAlreadyExists`, when a
unique index refuses the row and no role of that name is there.

### 14. Code that no longer compiles

`dart analyze` finds these; `dart fix --apply` repairs the two marked with
an asterisk.

| Removed | Use |
| :-- | :-- |
| `AuthManager(onWarning:)` * | nothing; it was not called since 1.28 |
| `mcpRefusedCommands` * | `mcpNeverOffered` |
| `mcpProductionRefused` | `mcpProductionOnlyInTerminal`, which names more commands |
| `AuthState.token` | the guard (`Auth.tokenGuard(name).currentAccessToken()`, `Auth.jwtGuard(name).claims()`), or `setToken(name, token)` and `tokenOf(name)` |
| `DistinctRule.distinctKeyDepth` | nothing |
| `QueueLockKeys.legacy...`, `uniqueKeysOf`, `JobProcessor.legacyDebounceKey` | `QueueLockKeys.unique`, `overlap`, `debounce` |
| `DaragicExportCommand`, `buildDam`, `damLock`, `damSections`, `damUnsupported`, `damVersion` | the tools of `dartisan mcp:serve` |

- `currentAccessToken()` and `claims()` return a `Future`, which
  `AuthState.token` did not: `await` them, so a function that was synchronous
  becomes `async`.
- **The first argument of `QueueLockKeys.unique`, `overlap` and `debounce` is
  the display name of the job**, which is its class name unless you changed
  it (`SendInvoice`), not the job name (`send-invoice`) that `legacyUnique`
  took. With the job name the code compiles, but the key is another one:
  releasing it frees nothing, and no error says so. Pass `job.displayName`,
  and `hashed: true` for a job that sets `uniqueKeyHashesDisplayName`.
- A `switch` over `JwtAlgorithm` or `JwtKey` that names every case needs one
  more, for `rs256` and `RsaJwtKey`.

### 15. New public names can clash with yours

A file that uses one of the names below, and imports both the package and
another library that declares it, no longer compiles (`ambiguous_import`):
hide the package's name in that file, or rename yours.

- `package:daravel`: `AdvisoryLock`, `AdvisoryLockingDriver`,
  `CacheTypeException`, `CacheUnreachableException`, `CancelOnTimeout`,
  `DamagedCacheEntryException`, `DatabaseObstacle`, `HttpBreakerException`,
  `IdempotentMiddleware`, `JsonWebKeySet`, `JwksVerifier`,
  `JwtKeysUnavailableException`, `LeveledHealthCheck`, `MemoryThresholds`,
  `MigrationLockException`, `RsaJwtKey`, `ServerTransport`,
  `ServerTransportExchange`, `ServerTransportInfo`, `ServerTransportListener`,
  `ServerTransportResponse`, `ServerTransportUnavailable`, `ShutdownPhase` and
  `secretUrlPaths`
- `package:daravel_redis`: `RedisUnavailableException`
- `package:daravel_test`: `RedisOutage`, `Storm` and `TestRedis`
- `package:dartisan_cli`: `ApiBreakingCommand` and `CheckCommand`

### Also worth knowing for 1.31

- `Retry-After` of a refused request (load shedding, a full hashing or
  conversion queue) is 1, 2 or 3 seconds, where it was always 1.
- `CompressResponseMiddleware` sends a body of 1 MiB or more uncompressed
  when no worker isolate is free within 2 seconds
  (`HTTP_COMPRESS_OFFLOAD_WAIT`), where it waited without end.
- `Cache.flexible` computes a missing value once, as `Cache.remember` does,
  and callers in other isolates wait for it. When the callback takes more
  than 10 seconds they get a `LockTimeoutException`: pass a longer
  `lockTimeout:` to `Cache.store().flexible(...)`.
- Callers that waited together for one `Cache.remember` or `flexible` get a
  copy each, where the store keeps JSON (`redis`, `file`, `database`,
  `tiered`). They shared one object, and a change to it.
- A date cast throws a `FormatException` for the text `infinity` and
  `-infinity`, which a PostgreSQL timestamp can hold, as Carbon does. It gave
  null.
  `SELECT COUNT(*) FROM events WHERE ends_at IN ('infinity', '-infinity')`
  finds them. Give the column a `Cast.custom` where you want null.
- A personal access token whose `expires_at` is not a date, or is
  `-infinity`, counts as expired. `NULL` and `infinity` still mean never.
- The `timeout` of `Concurrency.run` covers the start of a worker isolate
  too.
- With `APP_DEBUG=true` a `404` or `405` that no route answers has a
  `solutions` key in its JSON, and a browser gets the error page; not with
  `APP_ENV=testing`, so your tests see the bodies they saw.
- `HASH_QUEUE_TIMEOUT` covers the start of a hashing isolate too. A value of
  a few milliseconds can refuse the first logins of a process.
- `SIGTERM` while a server still boots lets the provider that is booting
  finish and releases what had booted, up to `SHUTDOWN_TIMEOUT`. The exit code
  is 0, where it was the signal's (143).
- With `APP_DEBUG=true` or `APP_ENV=testing`, attributes that mass assignment
  drops are named in a warning, once for each model and attribute.
- URLs in logs show less: an encoded URL that holds a secret is `***` whole,
  and a Slack, Discord or Telegram webhook ends after the known part of its
  path.
- A server that stays above 80% of the memory limit of its container logs
  one warning (`SERVER_MEMORY_WARN_PERCENT`, `0` for none).
- A worker that needs more than 30 seconds to boot can have them:
  `SERVER_READY_TIMEOUT`. A process of `APP_PROCESSES` that is started again
  after a crash has that time too, and is killed after it.
- `DB.transaction` waits for the lock of a unique job that its body pushed
  without `await`, and rolls back when the lock store does not answer within
  10 seconds.

### What is new in 1.31

- `router.post('/orders', orders.store).idempotent()`: a request sent again
  with the same `Idempotency-Key` gets the first answer, and the handler does
  not run twice. The generated Flutter client sends the key and repeats by
  itself. Laravel's core has no such option. A failure once the handler began
  is kept as well; after a `4xx` the next request runs.
- `JwksVerifier.firebase(projectId)` and `.google(clientId)` check the ID
  tokens of Firebase and Google, and `JwksVerifier` those of Auth0, Okta or
  Keycloak, as `CachedKeySet` of firebase/php-jwt does.
- `migrate` needs no `--isolated`: it always takes the lock, in the database
  instead of the cache, and a second release waits for the first.
- `HTTP_CANCEL_ON_TIMEOUT=enforce` stops the work of a request that ran past
  its timeout: its transaction rolls back and its query ends.
- `Http.breaker(service: 'payments')` stops calling a service that keeps
  failing, and `Http.withoutRedirecting()` is Laravel's.
- `Storm` and `TestRedis` in `daravel_test` play an outage in a normal test:
  Redis gone, a slow database, a full pool, an API that never answers.
- `dartisan check` runs format, analysis, lints, generated code and tests in
  one command, as you would chain Pint, Larastan and `artisan test`.
- `dartisan api:breaking --against=v1` names the API changes that break a
  mobile app built for an older version.
- `SERVER_MEMORY_RESTART_PERCENT=90` restarts a server in good order before
  the container's memory limit kills it, as `queue:work --memory` does for a
  worker.
- `ServiceProvider.shutdown()` stops what `boot()` started.
- `dartisan install native` adds `daravel_native`, a second HTTP engine that
  is experimental: `dart:io` serves until you set `DARAVEL_ENGINE=native`. Read
  [its limits](deployment.md#native-http-engine-experimental) first.

## Upgrading to 1.30

This part is for an application that runs on Daravel 1.29.x, whether it
stops at 1.30 or goes on. It lists the changes of 1.30 most likely
to stop such an application or to change what it does, the most severe
first, with what to do about each; the item numbers in it are its own.
Read its items 1 to 5 before you deploy: the first three change what a
server answers without a change to your code, and with some settings of the
next two a server no longer starts. An application still on 1.28 does
[Upgrading to 1.29](#upgrading-to-129) below first.

`dartisan upgrade` moves all Daravel packages. If you move only some, coming
from 1.29.2 or older: upgrade `daravel_mysql` together with `daravel`, also
when you do not use MySQL, since `dartisan_cli` needs it. `daravel_mysql`
1.29.2 and older do not compile beside `daravel` 1.30 or later:

```bash
dart pub upgrade daravel daravel_mysql
```

### Before you deploy 1.30

These changes of default behaviour reach a production server without a
change to your code. Check each before the first deploy; the numbers are
those of the items below.

- A server without `APP_ISOLATES` starts one HTTP isolate for each
  processor it may use, where it started one, and a cache without
  `CACHE_STORE` is shared by those isolates (item 1).
- **An engine of your own in the web process then runs several times at once**: a
  bot, a poller, a queue consumer or a timer that a provider or `createApp` starts.
  Four isolates are four engines, and each does the work, places the order or sends
  the message. Set `APP_ISOLATES=1` before the deploy, in the environment the server
  really reads, not only in `.env.example`
  (`git grep -nE "Timer\.periodic|Isolate\.(run|spawn)|runDetached|\.listen\(" -- lib bootstrap bin`
  finds most of them; item 1).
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
  a JWT gets `503` ([Also worth knowing](#also-worth-knowing-for-130)).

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
- State of your own (a static, a singleton) exists once in each isolate, and
  what a provider starts (a timer, a poller, a bot) runs once in each: with
  `APP_ISOLATES` unset, up to eight times where it ran once. Keep `APP_ISOLATES=1`, or move it to a command that runs as a service of
  its own, the scheduler or an embedded worker, before you allow more.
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
- **Take out a middleware of your own that wraps `TrustProxiesMiddleware`**
  (`git grep -n "TrustProxiesMiddleware"`), or set `TRUSTED_HEADERS` to the same
  headers as yours. With `TRUSTED_PROXIES` set, the framework does not see one
  inside another class, so both run, and the framework's honours every header of
  `TRUSTED_HEADERS`: all four (`for`, `proto`, `host`, `port`) when it is unset,
  also those that yours leaves out.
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
- After it, `getChanges()` holds what the increment wrote (`views`), no
  longer the columns of the `save()` before it: read those first.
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
`package:daravel_excel` `CellStyle`, `BorderStyle`, `HorizontalAlignment`,
`VerticalAlignment` and `XlsReader`; and in `package:daravel_test` `dartisan`
and `CommandResult`. A file that uses one of these names, and imports both
the package and another library that declares it, no longer compiles there
(`ambiguous_import`): hide the package's name in that file or rename yours.
The changelog lists every new name under "Upgrading can change what an
application sees" ([Versioning](releases.md#versioning)).

### Also worth knowing for 1.30

- While the cache store that holds the JWT denylist cannot be read, a
  request with a valid JWT gets `503 Service Unavailable` where its user is
  asked for, with every store. A cache store of your own that wraps a
  `redis`, `tiered` or `file` store must implement `StrictReadCacheStore`
  and pass `getStrict` and `manyStrict` on
  ([Authentication](auth.md#jwt)).
- On MySQL and MariaDB, a `DB.transaction` whose body catches a deadlock and
  goes on now fails with that error, or runs again with `attempts:`. It
  returned normally, although the server had undone what was written before
  the deadlock. Catch the error around `DB.transaction`, not inside it. This
  names the files that have a transaction and a `catch`; look whether the
  `catch` stands in the body, a plain one or `on Exception` too:

  ```bash
  git grep -lE --all-match -e 'transaction(<.*>)?\(' -e 'catch|on [A-Za-z]*(Exception|Error|Object)' -- '*.dart'
  ```

- `daravel_session` with `SESSION_DRIVER=database` writes a session without
  looking for its row first: with `INSERT ... ON CONFLICT` on PostgreSQL and
  SQLite; on MySQL and MariaDB it inserts and, when the row exists, updates it
  by `id`. So `sessions.id` must be the primary key or unique, as in Laravel's
  migration.
- On a Linux that does not know the lock command `F_OFD_SETLK` (some
  sandboxes, such as an old gVisor), the `file` cache store and a server of
  1.29 or earlier on the same directory do not see each other's locks: stop
  the old server before you start the new one.
- `guard.logout()` changes `session.id`: what you keep under that id
  elsewhere must move with it. `Session(id: x)` takes another id at `start()`
  when the store holds no session `x`: read `session.id` after it.
- A session handler or cache store of your own works as it is, with one more
  read before a session is saved. `ReplacingSessionHandler` and
  `ReplacingCacheStore` do it in one step.
- A Laravel application on the same session store should call
  `$request->session()->invalidate()` after `Auth::logout()`, as Laravel's
  guide has it. In a rolling deploy, sessions follow the rules of 1.30 once
  every server runs it.
- `Response.back(previous:)` follows only a path of this site, with its
  leading `/`, or a URL of its origin.
- A request with more than one `Host` line, equal ones too, gets `400`.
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
stops at 1.29 or goes on to a later release. It lists the changes of 1.29 most likely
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
The gate is asked about the user of the default guard, `AUTH_GUARD`, which is
`token` when unset. An application that registers only `web` sets
`AUTH_GUARD=web`, or a signed-in administrator gets the `403` too.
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
