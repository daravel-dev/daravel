# Cache, events, queues and scheduling

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#cache-events-queue -->
```dart
final total = await Cache.remember(
  'posts.count',
  5.minutes,
  () => Post.query().count(),
);

await Event.dispatch(const PostPublished(1));
await Queue.dispatch(const PublishPost(1)).onQueue('posts');
```
<!-- /include -->

## Cache

Stores: `process` (the default: shared by every isolate of the server
through the coordinator), `memory` (per isolate, LRU), `file` and
`database` (Laravel's `cache` table). `Cache.remember`, `flexible` (stale-while-revalidate),
`increment`, `pull`, `lock` (atomic locks, fail closed) mirror Laravel.
A lock on the `file` store holds across the processes sharing its
directory (a lock file) and across the isolates of each process (the
coordinator), taken and released in both together; it costs a few
milliseconds per acquire and release (about 2.5 ms on Linux, 5.5 ms on
Windows). `add`, `increment`, `decrement` and `touch` on the `file` store
are one step for every caller on the machine: the isolates of a server, its
processes, queue workers, a `dartisan` command. The callers of one key take
turns, other keys do not wait, and one that dies leaves no lock behind. A
turn costs less than a millisecond, handing it to another isolate or process
one or two more, so a key that every request counts is faster on `process`
or Redis. `replace` and `forget` of one key take turns of their own, so what
was forgotten is not written back by a `replace`, as in every store. `put` and `replace` do not wait for the turns of the first four: an
`increment` or a `touch` at the same moment can write the value it had read
over theirs. `flush` of the `file` store waits for no turn either: a `replace`
at the same moment can write its key back.
A lock on the `process` and `memory` stores ends by the time that has passed,
also when the system's time is set meanwhile; so a clock that is set forward
does not hand a lock on the `file` store to another isolate of the same server.
Across processes the lock file, as a row of the `database` store, holds the time
of day at which it ends: a clock set forward past it hands the lock to another
process while its holder still works, and one set back keeps a lock that nobody
released for that much longer. Let the time service slew the clock instead of
setting it.
`increment` on the `database` store counts only a whole number
(digits, or a whole number stored as one) and otherwise leaves the value
alone and throws, where Laravel's answers `false`; the `memory`, `process`
and `file` stores cut a fraction off (3.7 counts as 3) and count a value that is
no number as 0. That includes the string `'5'`, which Laravel's array and file
stores count as 5.
The `database` store's `key` and lock `owner` columns hold 255 characters:
a longer key, `CACHE_PREFIX` included, is refused with an `ArgumentError`
by every write but `touch` and `replace`, which find nothing under it (use a hash of
a long one). Cache values
are not shared between Laravel and Daravel (each serializes its own way):
give each its own `CACHE_PREFIX` on a shared table.
These tables keep whole seconds, as Laravel's: a cache value can end up to a
second before its `ttl` is over, on both. A lock's end is rounded up here, so
it lasts its whole `ttl` and up to a second more; one that Laravel takes can
end up to a second early.
On the `process` store, a lock the coordinator granted after its answer
timed out is released at once rather than held until its TTL, and
`lock.block` counts such a try as not acquired and tries again. An answer
that takes as long as the lock's `ttl` is `false`, for `acquire` and for
`refresh`: the lock ran out on the way. A read or a write that timed out is not
done later, so no write lands after the lock around it was released; `forget`
and `flush`, also of tags, are done however late.
Under a cancelled `CancellationToken` (a queued job past its `timeout`, for
one), `lock.block` stops waiting within about 10 ms with
`OperationCancelledException` instead of at its own timeout, and does not
take the lock: one acquired as the token was cancelled is released again.
A callback the lock already runs is left to finish.
`Cache.tags(['people', 'artists']).put(...)` tags entries and
`Cache.tags(['people']).flush()` forgets them, on the `memory` and
`process` stores and with [Redis](redis.md#cache-tags), where the keys are
Laravel's; `file` and `database` cannot tag, as in Laravel.

Every application has a coordinator, so `process` works everywhere: in a
server of several isolates it is the supervisor's, which they share; in a
server of one isolate, a console command, a test, a `queue:work` process
it is the application's own, and lives as long as that process; Horizon's
workers share the one of their process. Against `memory`, what changes:

- A JSON-shaped value crosses to the coordinator as JSON, so every read
  gets a fresh object, never the one stored: changing a list you read does
  not change the cached one. JSON-shaped is an allowlist: strings,
  booleans, null, integers, finite doubles, and maps and lists of exactly
  the classes `jsonDecode` and the literals `<String, dynamic>{}`,
  `<String, Object?>{}`, `<dynamic>[]` and `<Object?>[]` build
  (`ProcessStore.isJsonShaped`). A fixed-length or unmodifiable
  `List<dynamic>` is one too (the VM reports it as that type), and is read
  back growable.
- Any other value keeps its type and meaning: a typed collection
  (`Map<String, int>`, `List<String>`, what a map literal of ints gives), a
  constant map, a map that compares keys by identity or in its own way, a
  cast or `Delegating*` wrapper, NaN, a `DateTime`, an object of your own
  crosses as the object, copied between isolates, so
  `Cache.get<Map<String, int>>` and `Cache.remember` find it again. Where
  the coordinator is the application's own (one isolate, a command, a
  test), a read gives the object stored, as with `memory`: do not change
  it after you cache or read it. With several isolates every read is a
  copy, also in the isolate that stored it, unless `CACHE_PROCESS_L1_TTL`
  is set: the near copy is then one object that the reads of an isolate
  share, in the isolate that stored the value the very object stored, so
  the same rule holds. A value that cannot be sent between isolates (a closure, a socket)
  fails with several isolates, at once, with the error of the send.
- The store keeps `CACHE_PROCESS_MAX_ENTRIES` (10 000) values for the
  whole server. When it is full, expired ones make room; when there is none,
  the least recently used goes.

Locks, tags, `increment`, `remember`, `flexible`, the JWT denylist and
sessions of the `cache` driver work on it as on `memory`; sessions read
past the near copy of `CACHE_PROCESS_L1_TTL`, so a logout in one isolate
is seen at once in the others.
`CACHE_STORE=memory` keeps each isolate's values in that isolate, as the
default did before 1.30; `APP_ISOLATES=auto` then holds the server to one
isolate ([Operations](operations.md#app_isolatesauto)).

What `get`, `remember`, `rememberForever` and `flexible` give you is yours
alone to change on a store that keeps JSON (`redis`, `file`, `database`, and
`process` for a JSON-shaped value), whether it was stored, you computed it or
you waited for another caller that did; `memory`, `tiered`, and `process` for
any other value may give every caller the one object they keep, so copy it
before you change it.
Who waited gets a copy with the types the callback gave it, objects of your
own included, made as a message to another isolate is: a model in it uses the
database of the application, also when it was loaded through another
`DatabaseManager`. A value that cannot be sent to another isolate (it holds a
socket) stays one object for all who waited.

`Cache.flexible` serves the stale value while one background refresh per
key runs. When that refresh fails, the error is logged (the caller already
has its value) and the key is not refreshed again for 5 seconds, so a
failing loader does not run on every request; once the stale window is
over, or with nothing stored, the value is computed inline and its error
reaches the caller. A refresh that never ends keeps the next one from its key
for 15 minutes. A refresh looks at the key again before it stores, and drops
what it computed when the key was written or forgotten meanwhile. It still
writes last when that change falls between this look and its write, and it brings
back a key that was forgotten when the value ran out while it computed.
`Cache.remember` lets one caller compute a missing value: concurrent
misses in one isolate share that computation, and callers elsewhere poll
for the value (every 10 ms at first, up to every 100 ms) until it is
stored or the lock timeout passes, which throws `LockTimeoutException`.
`Cache.flexible` computes a missing value in the same way. With both, a
caller inside `DB.transaction` computes for itself, without the lock: the one
it would wait for may need the connection its transaction holds. Ask for an
expensive value before the transaction, where the misses share it. Laravel's
`flexible` runs the callback in every caller that misses. The lock timeout is 10 seconds
(`Cache.store().remember(..., lockTimeout: 30.seconds)`, `flexible` too):
give it the time the callback needs. While the callback runs its lock is
extended, up to 30 times the timeout, so a slow one is not started a
second time elsewhere, unless it keeps its isolate busy for longer than
the timeout without awaiting anything. A callback that never returns, such
as a request to another service without a timeout, therefore keeps its key
for those five minutes: callers elsewhere throw until then, and a caller in
its isolate that came meanwhile waits for as long as the callback does, for
good. Give what the callback waits for a timeout.

A store that keeps JSON (`redis`, `file`, `database`) gives a collection back
without its types: a `List<Map<String, Object?>>`, what
`DB.table(...).get()` returns, is read as a `List<dynamic>`. Asked for the
typed one, `Cache.flexible` and `Cache.remember` never find it and compute on
every call; `flexible` logs a warning that says so. Ask for the untyped one
and cast it:

```dart
final rows = await Cache.flexible<List<Object?>>(
  'stats',
  (1.minutes, 10.minutes),
  () => DB.table('stats').get(),
);
final typed = rows.cast<Map<String, Object?>>();
```

Every store counts its reads that found a value or none, the keys written
and the keys forgotten (`cache_operations_total{store,result}` on
[`/metrics`](operations.md#what-to-watch), `hit`, `miss`, `write` and
`forget`); a hit costs an increment and allocates nothing more. A read
also dispatches Laravel's `CacheHit` (with its value) or `CacheMissed`,
with the store's name, the key as you gave it and the tags, while one of
them, or `CacheEvent`, is listened to (`Event.listen<CacheHit>(...)`, a
stream or `Event.fake()`); a read nobody listens to dispatches nothing.
Laravel's `KeyWritten` and `KeyForgotten` are not dispatched. The re-reads
of `Cache.remember` under its lock are not counted.

`lock.refresh()` lets the owner of a lock make it last its `ttl` again
from now (`refresh(ttl)` for another time), so work with no firm upper
bound can hold a short lock and renew it while it runs instead of taking
a long one that stays after a crash:

```dart
final lock = Cache.lock('import:${file.id}', ttl: const Duration(seconds: 15));
if (!await lock.acquire()) {
  return;
}
try {
  for (final chunk in chunks) {
    await importChunk(chunk);
    if (!await lock.refresh()) {
      // It expired or another worker took it: stop.
      return;
    }
  }
} finally {
  await lock.release();
}
```

The owner check and the new end are one step in every store (Redis: a
script beside the release; `database`: one `UPDATE` of the row of this
owner that has not expired; `process`: in the coordinator; `file`: under
the lock file's mutex, both layers), so `refresh` answers `false`, and
extends nothing, when the lock expired, was released, or another owner
holds it. The new end is set, not added: a shorter time ends the lock
sooner. A time of zero or less is an `ArgumentError` and leaves the lock
as it was, since a refresh never frees a lock (`release` does); `acquire`
with such a `ttl` is not refused, but takes a lock that is free at once
(1 ms on Redis). Laravel's locks have no such call. A store of another package
gets it by implementing `LockRefreshingCacheStore`; without it, `refresh`
throws an `UnsupportedError`.

`acquire` and `refresh` also answer `false` when the store took as long as the
lock lasts (a slow disk, a statement that waited): it is over by then, and
another may hold it. Choose a `ttl` well above the time a write may take.

`Cache.flush()` and `dartisan cache:clear` remove the values but keep the
locks, as Laravel's array and database stores do, so a clear in production
does not hand a held lock to a second holder; `Cache.flushLocks()` and
`cache:clear --locks` release them. That holds for every store, `redis` and
`tiered` too, also when locks and values share one Redis database
([Redis](redis.md)). With a store of another package that does not
implement `LockFlushingCacheStore`, `flushLocks` throws an
`UnsupportedError` and `cache:clear --locks` clears nothing and exits with
1. The `database` and `file` stores delete
an expired entry when it is read; keys written once and rarely read again
(rate-limit windows, revoked token ids) are deleted by `dartisan
cache:prune-expired [store]` (schedule it hourly), by a lottery on 2 in 100
database writes (as Laravel prunes `cache_locks`) and by a background pass
of the file store at most once an hour. The empty files in `mutex/` of the
`file` store are its locks: at most 1,025, however many keys there are, and
never deleted.

The `file` store writes an entry to a temporary file and renames it, so a
crash of the process or a full disk leaves the old entry, never half of a new
one. It does not wait for the disk: a power failure can take back the last
seconds of writes or leave damaged files. `get` and `remember` take such a
file for a miss, and the next `put` replaces it. `getStrict` throws a
`DamagedCacheEntryException`, and `add` answers `false`, since the key was
there, until the file is older than the `ttl` it is given (without one,
until a `put` or `forget`); a counter starts over. `FileStore.putDurably` waits for the disk (one or more `fsync`s), for
the few entries that must not be lost.

## Events

`Event.listen<OrderShipped>((event) async {...})` or listener classes in
`bootstrap/listeners.dart`. `Event.dispatchAfterCommit` waits for the
current transaction. Queued listeners run through the queue.

## Queues

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#job -->
```dart
final class PublishPost extends Job {
  const PublishPost(this.postId);

  final int postId;

  @override
  String get jobName => 'publish-post';

  @override
  Map<String, Object?> toJson() => {'post_id': postId};

  @override
  Future<void> handle(JobContext ctx) async {
    final post = await Post.findOrFail(postId);
    await post.update({'published': true});
  }
}
```
<!-- /include -->

Jobs are registered by name in `bootstrap/jobs.dart`
(`JobDefinition('publish-post', (json) => PublishPost(...))`), because
Daravel does not use reflection. Drivers: `sync`, `database` (Laravel's `jobs`
/ `failed_jobs` tables) and `memory`. Retries, backoff, timeouts, unique jobs,
job middleware, `queue:work`, `queue:failed`, `queue:retry` and `queue:restart`
are supported. Dispatch inside a transaction is deferred until commit by
default. The `sync` driver runs a job inside its dispatch and never tries it
again: as in Laravel it fails at its first exception, whatever its `tries` or
`retryUntil`. Unlike in Laravel the dispatch does not throw that exception: the
job is recorded as failed and `dispatch` returns. It runs in the dispatching
isolate: a loop that dispatches through it without real I/O (retrying jobs that
fail again at once against an in-memory store) can keep the isolate busy with
microtasks, so a timer around that loop (a `timeout`, a time budget) does not
fire until the loop ends.

### Attempts, timeouts and `retry_after`

- The database queue runs each job at least once, as Laravel's does, not
  exactly once: a worker that loses its connection after a job ran, or is
  killed, leaves the job to run again after `retry_after`. A transient error
  on the delete after a job ran (a deadlock, SQLite busy or locked) is
  retried for half of `retry_after`, so it no longer runs a job twice, but
  jobs must still be idempotent: make a second run harmless (check whether
  the work is done, an idempotency key in a unique column) or keep one
  dispatch at a time (`ShouldBeUnique`). SQLite with several workers makes
  busy errors, and so these retries, more likely.
  The Redis queue promises the same, at least once and not exactly once, and
  so does `queue:retry` there: a retry whose answer or commit is lost after
  the push leaves the record in `failed_jobs`, and the next one runs the job
  again.
- A job that fails for good is written to `failed_jobs` first and then
  removed from its queue, in one transaction when the queue and
  `failed_jobs` are tables on the same connection; Laravel removes it first.
  When that write fails (the table missing, the database refusing), the job
  stays in its queue and runs again after `retry_after`, and the worker logs
  the error at `error` level (at most one entry a minute, with the number
  left out), so alert on those entries.
- On Redis the removal is a step of its own, and its reply can be lost. The
  worker then asks once more. A job that another worker has by now is left to
  that worker: the record is taken back and no failure is announced. When there
  is no answer again, or the job is no longer there, nobody can tell what
  became of it. The worker then keeps the record and announces the failure,
  since one told twice is better than one never told. So a `JobFailed`
  listener, and the job's `failed()`, must stand:
  - the same failure more than once;
  - a failure of a job that is still in the queue, or that another worker has
    finished: `JobProcessed` can come before it or after it;
  - no call at all, when the worker dies after the record, or when somebody
    has retried the job, and a worker has taken it, before the first one could
    ask again.

  Make a second call harmless (the event's `uuid` names the job), and do in
  `failed()` nothing that is wrong when the job is done after all: ask the
  database whether the order is paid before you cancel it. `queue:retry`
  refuses such a job while it is in the queue, and runs it again once another
  worker has finished it.
- `tries` counts every reservation, including a release by middleware
  (`WithoutOverlapping`, `RateLimitedJob`) or `ctx.release()`. As in Laravel, a
  worker that dies uses up a try too, even before the handler began: with
  `tries: 1` (the default) such a job fails without having run. A job reserved
  again after its last try fails with `MaxAttemptsExceededException` without
  running, as in Laravel, and so does a job reserved after its `retryUntil`
  (`queue:retry` starts that window again); a job released until a lock frees
  up needs `tries` (or `retryUntil`) that cover the wait. `int? get maxExceptions` fails a job after that many
  exceptions, however many tries are left. On the database queue `tries: 0`
  (unlimited) ends at 255 attempts, the most Laravel's `attempts` column
  (`TINYINT UNSIGNED`) holds: a job reserved that often fails with
  `MaxAttemptsExceededException` without running, and the jobs behind it
  keep running (Laravel's increment fails there on MySQL).
- A job that calls `ctx.release(delay)` and then throws, or runs out of time,
  waits for that `delay` and not for its `backoff`, as in Laravel. On its last
  try it fails.
- `queue:retry all` leaves a job in `failed_jobs` that it cannot push back, such
  as one on a queue connection that this application does not have, names it on
  stderr and goes on with the others. It ends with exit code 1 then.
- While the store of the `WithoutOverlapping` locks is down, its jobs do not
  run. Each try then waits 5 seconds before the next, later up to a minute (or
  the job's `backoff`, when that is longer), and does not count towards
  `maxExceptions`. It is still a try: `tries` (or `retryUntil`) decides how
  long an outage such a job outlasts. `RateLimitedJob` counts in the worker's
  own memory meanwhile.
- Dart cannot stop a running future, so a handler past its `timeout` keeps
  running. Its `ctx.cancelled` is set, and it runs with `ctx.cancellation` as
  `CancellationToken.current`: a `DB.transaction` it is still in rolls back
  with `OperationCancelledException` instead of committing. Its next query,
  `Cache.lock`, `Http` request or dispatch throws that exception and does
  nothing. Only a dispatch from a `DB.transaction` that has committed is still
  queued, as the change it belongs to is there. The query the handler is in is
  stopped on PostgreSQL, MySQL and MariaDB, and the connection of its `Http`
  request is closed.
  `token.remaining` is the time left, for a client with a timeout of its own.
  `WithoutOverlapping` keeps its lock until `expiresAfter`. A worker whose job
  timed out and was released stops with exit code 1, so the process manager
  starts a fresh one. It does so too when the queue's store is down and the
  job can be neither released nor failed: the job stays reserved
  until `retry_after`, and runs again then if it has tries left. The process
  manager also sets the wait between two starts (see the units in
  [Deployment](deployment.md)). A worker that ends for any other reason (`--max-time`,
  a stop signal) does not wait for such a handler either: once its
  application has shut down, the process ends, with whatever the handler
  still did. The same goes for any command whose jobs ran past their
  timeout.
- The `timeout` is that of the whole attempt, as in Laravel: job middleware
  counts towards it, and one that waits for ever fails or releases the job
  like a handler that does. The handler of an attempt given up in its
  middleware does not begin any more. Middleware around a handler past its
  timeout gets the `TimeoutExceededException` from `next()`, and has 5 seconds
  to clean up. The attempt stays one that ran out of time when a middleware
  catches it, or throws something else: only `ctx.delete()` there drops the
  job. A job that called `ctx.delete()` and then throws stays deleted too.
- The listeners of `JobProcessing`, `JobProcessed`, `JobExceptionOccurred` and
  `JobFailed`, and `failed()`, come on top of that: each event, and the hook,
  is waited for as long as the job's `timeout` (that of `--timeout`, when the
  worker has one), and a minute at least. Then the
  worker logs an error and goes on without them, as it does when one throws.
  Under Horizon that time ends earlier: it kills a worker whose job is not
  over at its `timeout` plus `HORIZON_KILL_GRACE`, counted from the
  reservation, listeners included.
- A `timeout` is cooperative: it marks the job and cancels what checks
  `ctx.cancelled` or the cancellation token, but it does not stop
  CPU-bound synchronous work.
- Cancelled work still finishes what must be finished: `lock.release()`, the
  callbacks of `DB.afterRollback`, those of a transaction that has committed,
  and work others wait for (the `compute` of `Cache.remember`, the background
  refresh of `Cache.flexible`). Wrap clean-up of your own that runs a query:
  `await CancellationToken.uncancellable(() => row.delete())`.
- Steps that belong together go through `CancellationToken.unbroken`, such as
  a captured payment and the row that records it: a cancel between two of
  them no longer stops the rest, and work already cancelled does none.
  `syncRoles`, a dispatch and the other changes of Daravel that take several
  steps run this way.
  It holds for a transaction opened inside it. One opened around it rolls
  back at the cancel, whatever runs in it: the steps go on, and what they
  write to that transaction fails or is gone, so the payment is captured
  without its row. Write `unbroken(() => DB.transaction(...))`, not the other way round.
- A job of the `sync` queue dispatched by cancelled work is cancelled with
  it, and is then recorded as failed; dispatched after the cancel, it is
  refused with `OperationCancelledException`.
- Code that waits can give up as soon as the token is cancelled rather
  than at its own timeout. `token.whenCancelled` is a future that
  completes on `cancel()`, or at once for a token that is already
  cancelled. `token.onCancel(callback)` calls back once, in the zone it
  was added in, and returns a listener to `remove()` when the wait ends
  first. Prefer it for a wait repeated over the token's life, since the
  token holds what waits on `whenCancelled` until it is cancelled.
- A handler doing long synchronous work (rendering a PDF, encoding a large
  JSON) blocks its isolate: its own timeout cannot fire until it returns.
  Under `daravel_horizon` the master judges a worker that runs a job by that
  job's timeout (the plan's `timeout` when set, otherwise the job's own),
  not by its heartbeats. It kills the worker once the job has run past that
  timeout plus `HORIZON_KILL_GRACE` (10 seconds), and at the latest one
  heartbeat (at least a second) before the queue may give the job to
  another worker: `QUEUE_RETRY_AFTER` after the reservation on Redis, and
  up to a second earlier on the database queue, which stores the
  reservation in whole seconds (2 to 3 s for a `retry_after` of 3 s). The
  driver says when (`QueuedJob.reservedUntil`), and the master sets a timer
  for each job. Boot refuses a `QUEUE_RETRY_AFTER` that would leave a job
  less than a second.
  The master and its workers must use the same `QUEUE_RETRY_AFTER`; when
  they do not, the master kills by the earlier of the two (up to a second
  early) and warns once per supervisor.
  A worker extends the reservation of a job that keeps running (awaiting,
  not blocked) and tells the master, which moves its limit along: under
  Horizon every half of what the master leaves the job, so with a
  `QUEUE_RETRY_AFTER` of 3 s on the database queue every 0.5 s, two writes
  a second per running job (44 s for the default 90 s). An extension the
  master does not hear of in time only makes it kill early, never run the
  job twice.
  - The killed attempt counts once. The master then decides, from the
    job's retry settings alone (never its data), what Laravel's timeout
    handler decides: the job fails when its tries are used up or its
    `retryUntil` has passed, when this timeout is its last allowed
    exception (`maxExceptions`), or when it has `failOnTimeout`. Otherwise
    it is available again at once (no backoff).
  - A job that fails is marked first, and the worker that reserves it next
    fails it without running it, with `TimeoutExceededException` ("NAME
    has timed out."): its `failed_jobs` row, its `failed()` hook and the
    `JobFailed` listeners run in that worker's application. The master runs
    none of the job's code, since a job that blocked its isolate could
    block the master's the same way. Unlike Laravel, the failure is
    therefore recorded at that next reservation, not at the moment of the
    timeout; in between the job looks available.
  - With the kill the master asks the queue to hold the job's reservation
    for another `QUEUE_RETRY_AFTER`: it has that long to decide and to mark
    the job, however near its end the kill was. The database and Redis
    queues can do that (`ExtendingQueueDriver`). With another driver, or
    when the signal store does not answer in that time, the job is left to
    `QUEUE_RETRY_AFTER`, so the master never releases a reservation another
    worker may hold already. Nothing is marked then: a job with no tries
    left fails on its next pop with `MaxAttemptsExceededException` ("may have previously
    timed out"), and a `failOnTimeout` job with tries left runs again. The
    same holds when the queue has no signal store (`QUEUE_SIGNAL_STORE`).
  - The killed attempt itself dispatches no `JobExceptionOccurred`.
    `horizon:list` and the `JobTimedOut` event show each such attempt with
    its fate: "will fail on next reservation", "made available again" or
    "left to retry_after".
  - `dartisan horizon:list` shows such a worker as busy and "not reporting
    for N s", and lists the attempts killed past their timeout.
  - Only an idle worker that stops answering is killed after four
    heartbeats (its lease). A worker reports a job the moment the driver
    reserved it, before `fromJson`: one blocked in a job's `fromJson` is
    known to run that job, judged by the job's timeout as a running one is. What is left is only the driver's own I/O
    before the pop returns, where no application code runs.
  - A `HORIZON_HEARTBEAT_MS` under a few hundred milliseconds gets healthy
    workers killed on a busy host (their lease is four heartbeats);
    `dartisan doctor` and boot warn under 250 ms outside `APP_ENV=testing`.
  - The master's limit counts from the job's *reservation*, as the driver's
    `retry_after` does; the margin is only a reserve for the master
    deciding late and the kill (about 0.1 ms). The processor's
    timeout counts from the start of the middleware, so the master's limit
    comes earlier by `fromJson` and the `JobProcessing` listeners;
    `HORIZON_KILL_GRACE` covers the usual difference.
  - Synchronous work that must not keep a worker silent belongs in an
    isolate of its own (`Concurrency.run`).
  - Known limits: a worker in another process or on another host (another
    server, a Laravel worker on the same table) whose clock is δ ahead may
    take the job δ early, which the margin covers only while δ stays below
    it less the master's lateness. A process suspended past the end of a
    reservation (a sleeping laptop, a paused VM) resumes with the kill and
    another worker's pop racing. The Redis stream engine counts the reservation on
    the Redis server's clock, so a server clock that runs fast or jumps
    ahead shortens it.
- An asynchronous error that a handler leaves uncaught (a future it does not
  await) fails the attempt once the handler has returned, never while it
  still runs.
- The database and Redis queues give a reserved job to another worker after
  `QUEUE_RETRY_AFTER` (90 seconds). From the moment it takes a job, the worker
  extends its reservation every half `retry_after`, so a long job, or one that
  waits for a slow `JobProcessing` listener, is not run twice at once. Before
  the handler begins it does so for as long as a listener is waited for (the
  job's `timeout`, a minute at least), no longer; and again while listeners of
  `JobExceptionOccurred` run, before the failure
  is recorded or the job released.
  The job of a worker that stops responding waits `retry_after`. As in
  Laravel, keep `QUEUE_RETRY_AFTER` above the longest job `timeout`: the
  worker warns when a job's timeout (or `--timeout`) is not below it.
  On Redis and the database queue, a worker that lost its reservation
  anyway (a handler that blocked its isolate past `retry_after`, so the
  extension could not run) no longer deletes or releases the job another
  worker has taken since: the call does nothing, and the worker logs one
  warning per job ("ran past retry_after"). It does not start such a job
  either, sends no `JobProcessed` for it, and leaves its unique lock to the
  worker that has the job. On Redis that goes for a job, too, that was only put
  back into the queue meanwhile. The try is used up: a job with `tries: 1` then
  fails with `MaxAttemptsExceededException` without having run. Each further try
  makes up for one such loss; no number of them promises that a job runs. When
  the other worker has finished by then, the job
  is not in the queue any more, as after a `queue:clear`, and both send
  `JobProcessed` (also when the other worker failed it). When the job of such a
  worker fails, it announces nothing (`failed()`, `JobFailed`): that is for the
  other worker. Raise `retry_after` above the
  longest job when you see it. Laravel's database queue checks only that
  the row exists.
- The database queue reads past jobs a Laravel app pushed onto the same
  queue with a cursor, and finds a job below it that falls due, is
  released or reclaimed later by its `available_at`: keep the workers'
  clocks within a few seconds of each other (5 s of slack), or such a job
  may wait up to `retry_after`. The cursor needs the integer ids of
  Laravel's `jobs` table.
- `Queue.dispatch(job)` pushes the job even when nothing awaits it (in a
  microtask, after the setters chained on it), as Laravel pushes a
  `PendingDispatch` when it goes out of scope. Awaiting it gives the job id
  or the error of the push; a failed push that nothing awaits is logged.
  In a `DB.transaction` whose commit the job waits for, it then also rolls the
  transaction back with that error when the unique lock could not be taken, as
  the exception of the dispatch does in Laravel: otherwise the change would
  commit and its job would be missing. To commit without the job, say so:
  `Queue.dispatch(job).ignore()`, or a `catchError` of your own. A `then` or
  `whenComplete` on the dispatch counts as handled too, so await it. A
  `Queue.push`, a mail or a notification cannot say so: one that is still on its
  way when the body returns, and then fails before the commit, rolls the
  transaction back whatever handles its future. A push that fails after the
  commit cannot undo it: `DB.transaction` throws its error, and the event
  `JobPushFailedAfterCommit` is sent. As in Laravel, a process that dies between
  the commit and the push loses the job, and leaves its unique lock until
  `uniqueFor` ends: with the queue in the same database, `beforeCommit()` makes
  the job part of the transaction.

An idle worker waits up to `--sleep` (3 seconds, as Laravel's) between
empty polls, but a push wakes it at once: on PostgreSQL the database queue
sends a `NOTIFY` that every worker on every machine hears, and the memory
queue wakes the workers of its isolate. MySQL and MariaDB workers poll as
Laravel's do.

`queue:work`, `queue:restart` and the server are separate processes, so
what they share lives outside them. With the database queue, unique-job
locks are kept in the `database` cache store (Laravel's `cache_locks`
table), and `queue:restart` / `queue:pause` signals in the `file` store,
which reaches every worker on the machine; `QUEUE_SIGNAL_STORE=database`
reaches workers on every machine.

When the worker's own bookkeeping fails, the job is not lost and the worker
does not stop:

- A `JobProcessing`, `JobProcessed`, `JobExceptionOccurred` or `JobFailed`
  listener that throws is logged; the job is still removed, released or
  recorded as failed, and its unique lock released.
- When the database or the cache fails (a worker started during an outage, a
  signal store on a full disk), the worker logs the first error with its
  stack trace and then at most one a minute, waits longer between polls
  (`--sleep`, doubled after each further error, up to a minute, with
  jitter), and carries on once they are back. While a `queue:pause`
  flag cannot be read, what the worker read last holds; one that it never
  read counts as not paused. On PostgreSQL a `LISTEN` that cannot be opened,
  or that drops, is opened again 30 seconds later
  (`DatabaseQueue(listenRetry:)`); meanwhile the worker polls.
- When a job fails because what it needs is away for now (the database, Redis,
  and what you name with `exceptions.unavailable<T>()`), the worker waits
  before it takes the next one: `--sleep`, and longer for each further job in a
  row that fails so, as above. The job itself has used up a try. Without the
  wait an outage of some seconds would use up every try of every job that is
  queued elsewhere, on Redis for one. With `--stop-when-empty` the worker ends
  there and leaves the others to the next one. Laravel's worker ends in both
  cases, and its process manager starts it again.
- A push that fails releases the unique-job lock it took, so the next dispatch
  of the unique job is not skipped. When the connection to the database was lost
  during the push, the job may be on the queue all the same, and a further
  dispatch then queues a second one. A debounced dispatch replaces the ones
  before it only once it is queued, so when its push fails they still run; when
  the store fails just after the push, that is logged, and both may run; inside
  a transaction on the connection of the cache table, when that is not the
  default connection, it is thrown, so that the transaction rolls back. When the
  lock store is down at that moment too (the queue and the locks in one
  database that goes away just after the commit), the order is stored, its
  job is not queued, and its unique lock stays for now. The next dispatch for
  that order in the same isolate is queued all the same. For the others the
  isolate tries the release again for an hour, whenever it pushes a job or its
  worker looks for one. When it ends before, or does neither, the lock stays
  until `uniqueFor` has passed, and the dispatches elsewhere are skipped until
  then, for a year when the job sets no `uniqueFor`.
- On the Redis queue, as on the database queue, a job whose payload does not
  decode is removed and recorded in `failed_jobs`.
- A finished unique job gives its lock back together with its row when the
  queue and the locks are in one database, and before it is removed otherwise,
  as in Laravel. A worker killed in between leaves a job that runs again, not an
  id that is skipped. When the lock store is down then, or does not answer
  within five seconds, the job is removed all the same: the worker logs one
  warning with the job and its key, and tries the release again for an hour, as
  long as it takes jobs. A dispatch that is skipped
  because the lock is held is logged at `notice` level, once per id and hour in
  each isolate, and otherwise at `debug`.
- `queue:clear` gives back the unique locks of the jobs that waited, which
  Laravel's does not; a job that a worker has reserved keeps its lock until it
  is done. When that worker is killed, or cannot tell the queue how the job ended,
  before it has given the lock back, nobody does: it stays until `uniqueFor` has
  passed, for a year when the job sets none. A job that is
  pushed meanwhile stays, with its lock, on the `database` queue; on Redis it
  stays, or goes and gives its lock back. A reservation older
  than `retry_after` counts as a job that waits: a worker that blocks its
  isolate for that long may be running it still, and the same id can then be
  dispatched beside it.
- `serve` refuses `QUEUE_UNIQUE_LOCK_STORE=memory` with several isolates or
  the embedded queue worker: each isolate would keep locks of its own.
- `queue:work --memory=128` stops the worker with exit code 12 once the
  process uses that many megabytes, as Laravel's `--memory` does (no limit
  by default, nor with `0`).

For monitoring and operations (the hooks a Horizon-style dashboard builds
on):

- `List<String> get tags` on a job (for example `['user:42']`) is stored in
  the payload's `tags` key.
- `Queue.connection().oldestWait('emails')` says how long the oldest ready
  job has been waiting.
- `dartisan queue:pause database:emails` stops every worker taking jobs from
  that queue (running jobs finish) until `dartisan queue:continue
  database:emails`; `QueueWorker.pause()` / `resume()` do the same for one
  worker.
- `dartisan down` holds every worker until `dartisan up`, but not one with
  `queue:work --force` ([Maintenance mode](deployment.md#maintenance-mode)).
- `Queue.manager.route<SendEmail>(queue: 'emails')` says where a job type goes,
  in one place. `withoutDelay()` on a dispatch takes back its `delay(...)`.
- `bool get deleteWhenMissingModels => true` drops a job whose model is gone. A
  missing model now fails a job at once, as in Laravel, instead of using up its
  tries.
- `Duration? get debounceFor` runs only the last dispatch of a burst with the same
  `debounceId`, that long after it. Without one (the default) all dispatches of
  the class are one burst, whatever they hold, as in Laravel: a job about one
  customer names that customer there. `debounceMaxWait` lets a long burst through:
  the first dispatch after that time does not wait. It still has to be taken by
  a worker before the next dispatch replaces it, so with dispatches closer
  together than the time a job waits for a worker (a backlog, or the 3 seconds
  between two looks of an idle worker on MySQL, `--sleep`), a burst can run
  later than that, or only once it ends. A job cannot be both debounced and
  unique. A dispatch that a newer one
  replaced does not run after it, whatever its own delay, nor is it tried again:
  the cache store remembers the newest one until an hour (or ten times
  `debounceFor`, when that is longer) after the last older one fell due. If the
  store loses that, or a queue stands still for longer, the older ones run too:
  a debounced job must be safe to run twice. While that store is down, its jobs
  wait between tries as those of `WithoutOverlapping` do, and one on its last
  try runs, replaced or not: with `tries: 1`, the default, that is at once.
  On MariaDB 11.6 or newer, with the locks in the `cache` table, a debounced
  dispatch that does not wait for the commit (`beforeCommit()`,
  `QUEUE_AFTER_COMMIT=false`) can undo the transaction it is in: when that has
  read before, and the same job was dispatched elsewhere since, the server
  refuses with error 1020. Let the dispatch wait for the commit, as it does by
  default, give the transaction `attempts:`, or put the locks on Redis
  (`QUEUE_UNIQUE_LOCK_STORE`).

### Pruning failed jobs and batches

`failed_jobs` and Laravel's `job_batches` grow until something deletes their
old rows. As in Laravel, two commands do it, usually scheduled daily:

```dart
void consoleRoutes(Schedule schedule) {
  schedule.command('queue:prune-failed --hours=48').daily();
  schedule.command('queue:prune-batches --hours=48 --unfinished=72').daily();
}
```

- `queue:prune-failed [--hours=24]` deletes the failed jobs whose
  `failed_at` is more than `--hours` ago and prints `N entries deleted.`.
  With the `sync` or `memory` connection, failed jobs are kept in the
  memory of the process where they failed, so a `dartisan` process finds
  none to delete.
- `queue:prune-batches [--hours=24]` deletes the batches whose
  `finished_at` is more than `--hours` ago. `--unfinished=N` also deletes
  the batches without `finished_at` created more than N hours ago, and
  `--cancelled=N` the cancelled ones (`cancelled_at` set) created more than
  N hours ago: Laravel compares `created_at` for both, not `cancelled_at`,
  and so does Daravel. Each prints its own line: `N entries deleted.`,
  `N unfinished entries deleted.`, `N cancelled entries deleted.`. The
  timestamps of `job_batches` are Unix seconds, as Laravel writes them.
  Daravel does not dispatch batches itself; it keeps the table so that a
  database can be shared with, or taken over from, a Laravel application.

The hours are whole numbers from 0 to 876000 (100 years), written in
digits only (no sign, no `0x`); any other value is a usage error (exit code
64) and deletes nothing. `queue:flush --hours` takes the same, from 1. A row exactly at the cutoff stays. The
cutoff is `Clock.now()` less the hours, so `Clock.travel` moves it in
tests. Rows are deleted 1,000 at a time, as Laravel does, each chunk in a
statement of its own, so a large table is not locked for the whole run.
From code: `App.make<DatabaseBatchRepository>().prune(before)` (and
`pruneUnfinished`, `pruneCancelled`), and
`App.make<QueueManager>().processor.failedJobs.prune(const Duration(hours: 24))`.

## Concurrency

`Concurrency.run` runs tasks at once on a pool of warm worker isolates, and
returns the results in order. It is Laravel's `Concurrency` facade, without
starting a process per task.

```dart
final [users, orders] = await Concurrency.run<int>([
  () => countLines(userFile),
  () => countLines(orderFile),
], timeout: 30.seconds);
```

Every task runs. Then the first failure, by position, is rethrown with its stack
trace. A task past `timeout` fails with a `TimeoutException`. `concurrency` caps
a run, and `Concurrency.maxWorkers` caps the pool, by default the smaller of the
processor count and 4. With `serve --isolates=N`, each isolate has its own pool.
The timeout starts when a task is handed to the pool, so it also bounds the
wait for a worker that other callers keep busy. `Concurrency.maxQueue` (no
limit by default) caps the tasks waiting for a worker; past it a task fails at
once with a `StateError` instead of queueing.
Under a cancelled `CancellationToken` (a queued job past its `timeout`, for
one), a task not yet taken by a worker fails with
`OperationCancelledException` and never starts; one already running is
left to finish, and the run reports the first failure as above.

A task runs in another isolate, and this is where it differs from Laravel, whose
tasks boot the application:

- Facades do not work there. Pass the values a task needs, and return a result.
- A closure sends all it captures, and closures in an async function capture its
  whole scope. A `Request` or a socket in scope fails with an `ArgumentError`, so
  build tasks in a small function, or use static ones.
- An isolate that you start and end yourself (`Isolate.spawn`, `Isolate.kill`)
  must not be in the middle of a `Directory.list()` then: on Linux and macOS, Dart
  before 3.15 can crash the whole process. `listDirectory(directory)` gives the
  same stream without that danger, and `listSync()` is safe too. In the isolates
  that Daravel starts (the workers of the server, of the queues, of Horizon and
  of this pool), `Directory.list()` is safe as it is, but for a `Directory` that
  was made elsewhere and sent there (send the path, and make it in the task), for
  one of `Directory.fromRawPath`, and where the application sets `IOOverrides` of
  its own: `listDirectory` is safe there too.

`Concurrency.defer` runs tasks on the workers after the response is sent, and logs
failures. For deferred work that needs facades, use `Request.defer`.

`Concurrency.runIfLarge(payloadBytes, task)` runs small work here, where crossing
to a worker costs more than it saves, and large work on a worker.

In tests, `Concurrency.sync(body)` runs tasks one by one in this isolate, and
`Concurrency.fake((fake) async { … })` also counts them with `assertRanCount` and
`assertDeferredCount`.

### Binary results

`Concurrency.runBytes` is `run` for tasks that return a `Uint8List`: a PDF, a
CSV, an image, a compressed body. A result of 32 KB or more comes back as a
`TransferableTypedData`, copied once in the worker and moved to the caller
without a second copy. `Response.computed` sends it as the body, also without a
copy:

```dart
final [pdf] = await Concurrency.runBytes([() => renderInvoice(data)]);
return Response.computed(pdf, contentType: 'application/pdf');
```

Return text, JSON included, from `run` as a `String`: the VM shares a string
between isolates instead of copying it, which beats any byte transfer.
`IsolatePayload.text` and `IsolatePayload.bytes` apply the same rule to your own
`SendPort`s: send `toWire()`, and call `IsolatePayload.fromWire` once, in the
receiving port's handler. A transferable can be received only once, so a message
sent to many ports stays a `String`.

## Context

Laravel 11's `Context` holds data about the current request, job or
command. Visible entries are added to every log record, and everything,
hidden entries included, travels with the jobs dispatched from there:

```dart
// A middleware
Context.add('tenant_id', tenant.id);
Context.addHidden('api_token', token);    // carried, never logged

// Later in the request, or inside the queued job minutes later
final tenantId = Context.get<int>('tenant_id');
```

`addMany`, `addIf`, `push(key, [values])`, `has`, `forget` and `all()`
complete it, with `getHidden`, `hasHidden`, `forgetHidden` and `allHidden`. Each request starts empty. Values
must be JSON-encodable, like job data, and hidden values are stored in the
job payload (the `jobs` table), so keep real secrets out of it.

Requests, queued jobs, scheduled tasks and commands each have a context of
their own. Code outside them (at boot, a task of `runDetached`, a timer
started at boot) shares one context for the isolate: it is never emptied,
its visible entries go into every log record made outside them, and it
travels with every job dispatched from there. Add to it only what
describes the whole process, and `forget` a key you added for one piece of
work: a loop that adds a new key each time grows it for the life of the
isolate. The listeners of a job's events (`JobProcessing`, `JobProcessed`)
share the context of the worker: what they add is there until the job is
done, and then the context is what it was when the worker began, as
Laravel's worker empties its own between jobs. Run two `QueueWorker`s of your
own each in a scope (`app.run(() => worker.run(…))`): in one scope they share
it, and the first job to end empties it for both. The scheduler does the same
as a worker each minute for the conditions of its tasks (`when`).

## Scheduling

`routes/console.dart` declares the schedule:

```dart
void consoleRoutes(Schedule schedule) {
  schedule.command('reports:send').dailyAt('13:00').onOneServer();
  schedule.job(const PruneTokens()).hourly().withoutOverlapping();
}
```

Run it with `schedule:work` (long-running) or `schedule:run` from cron;
`schedule:list` shows the next runs and each task's zone.

`schedule.command` takes a command's arguments as a list
(`schedule.command('db:backup', ['--keep=14'])`) or, as Laravel does, in
the same string (`schedule.command('queue:prune-batches --hours=48')`).
Under `schedule:run`, `schedule:work` and `serve`, a string with a blank in
it is split when the task runs, as a shell splits it: quotes group words, a
backslash escapes, nothing is expanded, and there are no shell operators
(`>`, `;`, `|`, `#` are passed as literal arguments). A quote left open, or
a backslash at the end, fails that task with an `ArgumentError`; the other
tasks run. The task keeps the string as written, as its name in
`schedule:list` and `onOneServer` locks, and a scheduler given a command
runner of its own receives the string as written.

`schedule:work` and the embedded scheduler begin with the minute under way,
so a restart that takes long loses no minute (Laravel's `schedule:work`
waits for the next full minute). Each task of the minute is noted as it
begins, and a scheduler that starts on the same machine within that minute,
after the old one or beside it, runs only the tasks that have not begun; the
old one, while it still works, leaves out what the new one has begun. A
task that had begun is not run again, also when it was cut off, and the new
scheduler does not wait for one that the old one still runs: a task that needs
the result of an earlier one has to check for it. The notes are in the default
cache store, which has to outlive the process (`file`, `database` or
`redis`); machines that share it need host names of their own. They are kept
for a day, in a store of one process for two minutes. Where a task cannot be
recognised it runs again rather than not at all: a store that is down, a new
container (it has another host name), a closure without a name (give it one
with `named()`), an old scheduler that a slow task held up for longer than a
day.
`onOneServer()` keeps a task to one run in all of these.

On `SIGTERM`, `schedule:work`, `schedule:run` and the embedded scheduler
start nothing new and wait for the tasks under way, background ones
included, for up to 30 seconds from the signal (`Scheduler.stop(drain:)`;
the embedded scheduler takes three quarters of the shutdown timeout left).
A task still running then has its
`withoutOverlapping` lock released and ends with the process, instead of
keeping the next runs away until the lock expires;
`dartisan schedule:clear-cache` releases the overlap locks that a killed
scheduler left behind. A task whose filter (`when`, `skip`) or lock throws
is logged and skipped (`ScheduledTaskSkipped` with reason `error`), and the
other tasks of the minute still run; so is one whose lock store does not
answer within 30 seconds, and one that runs several times a minute tries again
at its next time. An event listener that throws is
logged, and the task runs all the same. As in Laravel,
`onOneServer` locks name the task's expression and name and the minute the
run started, so a slow task before it cannot carry it into the next minute
on one server. The lock is kept for 23 hours from that minute (an hour in
Laravel), so a server that comes to the task hours late does not run it again.
One that comes more than 23 hours late leaves the task out, and the log says
so: nothing tells it any more whether another server ran it. Unnamed jobs of
one class are told apart by their data, and an unnamed closure needs
`named(...)`.

Cron expressions are read in `SCHEDULE_TIMEZONE` (Laravel's
`app.schedule_timezone`), or in UTC when it is not set, unless a task names
its own zone. Laravel falls back to `APP_TIMEZONE`; Daravel 1.x does not, so
upgrading never moves existing schedules, and `dartisan doctor` warns when
`APP_TIMEZONE` is not UTC while `SCHEDULE_TIMEZONE` is empty.
`schedule:list --timezone=Asia/Jakarta` shows the next runs in that zone.

```dart
schedule.command('reports:send').dailyAt('08:00').timezone('Asia/Jakarta');
schedule.job(const Digest()).dailyAt('09:00').timezone('America/New_York');
schedule.call(sync).hourly().timezone(7.hours); // fixed offset
```

IANA zones follow daylight saving time as Laravel does: a time skipped when
the clocks go forward runs that much later (02:30 runs at 03:30), and a time
repeated when they go back runs twice. (This assumes clock changes of at
most 3 hours, more than 3 hours apart, as in every current DST rule; a
one-off change such as Samoa's 24-hour jump in 2011 could misfire once.)
The zone database is compiled into
the binary (about 0.5 MB, with the alias names PHP accepts: `UTC`, `GMT`,
`US/Eastern`, ...); an unknown zone name throws at boot, and `dartisan lint`
reports it (`invalid_timezone`).

As in cron and Laravel, a task with both a day of the month and days of the week
runs on every day that matches either: `monthlyOn(31).weekdays()` runs on each
weekday and on the 31st. Use `when(...)` for a day that has to match both.

A field of a raw expression that begins with `*` is the exception: as in cron
itself, the day has to match both then. `cronExpression('0 0 */2 * 1')` runs on
a Monday with an odd date, where Laravel runs it on every odd date and on every
Monday. Write `1-31/2` instead of `*/2` for the days of Laravel.

Every frequency of Laravel's scheduler has its method, with Laravel's
defaults: `twiceMonthly(1, 16, '13:00')`, `daysOfMonth([1, 10, 20])`,
`quarterlyOn(4, '14:00')`, `yearlyOn(6, 1, '17:00')`, `everyOddHour()`,
`days([DateTime.monday, DateTime.thursday])` and so on. `lastDayOfMonth('23:30')`
sets the day `L` of the cron expression, which is looked up in each month:
Laravel writes the last day of the current month into the expression, which
is right there because every minute declares the schedule again.

While the application is down (`dartisan down`), a due task is skipped; add
`evenInMaintenanceMode()` to one that has to run all the same
([Maintenance mode](deployment.md#maintenance-mode)):

```dart
schedule.command('db:backup').hourly().evenInMaintenanceMode();
```

### Sub-minute tasks

As in Laravel 10.x and later, a task can run more than once a minute:
`everySecond()`, `everyTwoSeconds()`, `everyFiveSeconds()`,
`everyTenSeconds()`, `everyFifteenSeconds()`, `everyTwentySeconds()` and
`everyThirtySeconds()`, or `everySeconds(n)` for another `n` that is a
positive divisor of 60 below 60 (an `ArgumentError` otherwise).

```dart
schedule.job(const CollectResults()).everyTenSeconds().withoutOverlapping();
schedule.call(drain).everySeconds(12).named('drain');
```

The task is due every minute (a constraint set after it, such as
`weekdays()`, narrows the minutes), and the minute's run repeats it on the
seconds that are multiples of its interval (0, 10, 20, ... for
`everyTenSeconds()`) up to its last tick of the minute: `schedule:run`
started by cron stays until that tick ends (an `everyThirtySeconds()` run
started at :00 ends after its :30 tick, an `everySecond()` one with the
minute), and `schedule:work` and `serve --embed-scheduler` do the same every
minute. Ticks follow the scheduler's clock: a run takes one only while the
clock is in the run's minute, so a run held up past its minute leaves the
next minute to the next run, and a tick whose filters or locks answer only
after its minute ended does not start (`ScheduledTaskSkipped` with reason
`late`). A run that starts late takes the current tick at once. Filters are
checked at every tick. Minute tasks run as before, and an application
without sub-minute tasks still wakes once a minute. `schedule:list` shows
the interval after the expression (`* * * * * 10s`) and the next tick, and
`schedule:run` prints each result as it comes, with its time (a background
task as `RUNNING IN BACKGROUND` when it is dispatched).

A tick that finds the task's previous run still going in the same scheduler
is skipped (`ScheduledTaskSkipped` with reason `overlap`), never queued: a
25-second run of an `everyTenSeconds()` task skips the ticks at 10 and 20
and runs again at 30. When the clock passes several ticks at once (a long
pause), each of the earlier ones is skipped once (`overlap`, or `missed`
when the task was not running) and only the latest can run; when it passes
the end of the minute, the ticks left in it are skipped the same way.

Between processes and servers, two settings matter. `withoutOverlapping()`
and `onOneServer()` take their locks in the `QUEUE_UNIQUE_LOCK_STORE` store,
which must be one they share (`database` or `redis`): with the sync queue it
is `process` by default, a copy in each process, so two `schedule:run`
processes started by cron do not see each other's locks. And
`withoutOverlapping()` keeps runs of a task apart, taking its lock for each
tick, only for as long as the lock lasts (`expiresAfter`, 24 hours by
default): a run longer than that can meet the next one. It does not make a
tick run once across servers (each server runs it when the lock is free);
`onOneServer()` does that: the server that takes the minute's lock runs all
of that minute's ticks and the others stop trying until the next minute, as
in Laravel (one lock a minute, not one a tick). With both, the minute is
settled first, so a server without it never contests the overlap lock.

`SIGTERM` ends the repeats at once, without waiting for the next tick, under
`schedule:work`, `serve` and now `schedule:run` too. From the signal, the
ticks under way, background tasks and whatever the run itself still waits
on (a foreground task, a filter, a lock, the cache) get the drain: 30
seconds under `schedule:run` and `schedule:work`, three quarters of the
shutdown timeout left under the embedded scheduler. A stopped scheduler
takes no lock: a tick whose filter answers after the signal does not claim
the `onOneServer` minute, and a minute claimed while the signal arrived is
given back for another server to run. When the drain gives up,
`schedule:run` and `schedule:work` release the overlap locks of the tasks
still running (5 seconds at most), give the application's shutdown 10
seconds, and end the process (`Scheduler.stop()`, `Scheduler.finish()`,
`Scheduler.abandonedTasks`). Without a signal, `schedule:run` waits for its
background tasks before it shuts the application down; its exit code tells
how the foreground tasks ended and whether the background ones started, not
how a background task ended.

`dartisan schedule:interrupt` (Laravel's, for a deploy) makes the runs under
way start no further tick. It counts the interrupt in the default cache
store (`CACHE_STORE`) with the store's atomic increment: two at once both
count, a write that lands late never hides a newer one, and no clock is
compared, so servers need not agree on the time. A run reads the count
beside its first tick and stops at its next tick once the count grew; an
interrupt counted before that first read does not stop it, so a scheduler
started during the deploy runs on. On a store with no count yet, the run
writes a count of zero, so the first interrupt grows it. Delivery is best
effort: a run that cannot read the store goes on (the error is logged). The
Redis store reads a lost connection as a miss and fails the write of zero,
so a run whose first read failed takes the next count it reads as the one
it started from, rather than taking an earlier interrupt for a new one; an
interrupt counted while it could not read is missed. Clearing the store
while runs are under way loses the interrupts they would have seen. The store must be one the
scheduler reads from another process: a cluster store (`database`, `redis`)
or `file` on one machine; the command refuses a store in process memory,
whatever its name. A deploy restarts `schedule:work` and `serve` as usual;
`schedule:interrupt` is for `schedule:run` from cron, which would otherwise
repeat the old code until the minute ends.

Where Daravel differs from Laravel: each sub-minute task keeps its own
cadence beside the other tasks (Laravel runs a minute's events one after the
other, so a slow one delays the rest); ticks fall on fixed seconds of the
minute, while Laravel counts the interval from the previous check, so it
reruns a slow task as soon as the run ends; a tick that finds the task still
running in the same scheduler is skipped even without
`withoutOverlapping()`; Laravel's `schedule:run` clears the interrupt as it
starts, Daravel's compares a count with the one it read; and
`everySeconds(n)` is public (Laravel's `repeatEvery()` is protected).

Scheduled commands (`schedule.command(...)`) run beside each other when
their ticks or minutes overlap. Each run has its own command objects and
application, and an application that shuts down leaves the compute workers
(`Concurrency.run`) of the others running: they stop with the last
application of the isolate. They share the process's output, though: two
runs at once interleave their lines (the heading of one between the rows of
the other), and a spinner can overwrite another run's line. A command added
to the runner after it was built (`addCommand`) cannot be built again: its
runs take turns on that runner. Give it as a factory
(`DartisanRunner(createApp, commands: [ReportsCommand.new])`) for its runs
to overlap.

Run `queue:work` as a process of its own when its jobs can time out. Dart
cannot stop a handler that ran past its timeout, only the end of its process or
isolate does, and a scheduled worker shares that with the scheduler. When it has
to release such a job, the scheduler ends too, so that the next try does not
run beside the first:

- The other tasks of the minute under way still run, for up to 30 seconds after
  it. No new minute begins, and no scheduled worker takes another job.
- Then `schedule:work` ends with exit code 1, for its process manager to start
  it again, and so does `schedule:run`, as soon as its tasks are done. The
  embedded scheduler (`serve --embed-scheduler`) is started again by the server,
  which serves on.
- The job waits two minutes for its next try, or its backoff when that is
  longer. By then the first handler has ended, so a worker in another process
  does not run beside it either. The wait counts towards `retryUntil`: a job
  whose `retryUntil` passes meanwhile fails with `MaxAttemptsExceededException`
  without another try. Leave more than two minutes after the timeout there, or
  use `tries`.

One warning in the log says so. A task that runs longer than those 30 seconds is
cut off, as on `SIGTERM`. When the queue does not take the job back (its store is
down), nothing would hold it for two minutes: the scheduler then ends at once,
the embedded one too, and a second warning says so. Tasks under way are cut off,
and one started again within the minute runs the tasks of that minute again when
it cannot read which have begun.

In a test, freeze the clock: with `Clock.fake(...)` and no `clock:` given to
the `Scheduler`, `run()` travels the frozen time from tick to tick instead of
sleeping, so a whole minute runs at once. A foreground tick takes no frozen
time (the run waits for it), and a task that travels the clock itself
(`Clock.travel(25.seconds)`) plays a slow run; a background tick runs beside
the frozen clock and skips the ticks that come while it is still running.
A foreground task must not wait for a later tick of another task: frozen
time moves on only once the foreground ticks end, so that wait never ends.
Make the waiting task `runInBackground()`.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `Cache::flexible($key, [$fresh, $stale], fn)` | `await Cache.flexible(...)` | `Cache.flexible` |  |
| `SendEmail::dispatch()->withoutDelay()` | `.withoutDelay()` | `PendingDispatch.withoutDelay` |  |
| `public $deleteWhenMissingModels = true` | `bool get deleteWhenMissingModels => true` | `Job.deleteWhenMissingModels` |  |
| `#[DebounceFor(60)]` | `Duration? get debounceFor => ...` | `Job.debounceFor` |  |
| `(new WithoutOverlapping($key))->shared()` | `WithoutOverlapping(key, shared: true)` | `WithoutOverlapping.shared` |  |
| `->everyTenSeconds() / everySecond()` | `.everyTenSeconds() / .everySecond()` | `ScheduledTask.everySeconds` | Ticks on fixed seconds of the minute; a tick still running is skipped. |
| `php artisan schedule:interrupt` | `dartisan schedule:interrupt` | `Scheduler.interrupt` | Needs a `CACHE_STORE` the scheduler shares. |
