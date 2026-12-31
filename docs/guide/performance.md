# Performance

Daravel makes no performance claim without a reproducible number.
The harness in `bench/` builds the servers AOT and measures them:

```bash
cd bench
dart run bin/bench.dart --duration=10 --isolates=1,4 --out=results.json
```

It reports requests per second and p50/p95/p99 latency for:

1. `GET /ping` (framework overhead),
2. JSON plus one query,
3. validation plus an insert in a transaction,
4. eager loading two relations,
5. a throttled route (coordinator cost),
6. login (bcrypt in the compute pool),
7. a 64 KB multipart upload, parsed and read,
8. an SSE response of ten events, read to its end,
11. overload: scenario 2 under far more connections than the workers can
    serve, without a limit, with none set (what a server does by itself in
    production), with `HTTP_MAX_IN_FLIGHT`, and with
    `HTTP_MAX_QUEUE_DELAY` added (see [Deployment](deployment.md#load-shedding)),
    with clients that retry at once (closed loop),
12. the same four servers at a fixed arrival rate 1.5 times their capacity,
    from clients that do not retry (open loop, the case load shedding is
    for),

plus a Zone/facade microbenchmark, startup time and idle RSS for each
isolate count. Every scenario is also expressed relative to a plain
`dart:io` server measured in the same run; the nightly workflow fails when
that ratio drops by more than 10% against `bench/baseline.json`.
`--engine=native` measures the
[native engine](deployment.md#native-http-engine-experimental) instead of
the one on `dart:io`; the nightly workflow does both.

Internal targets (not public promises): `/ping` within 25% of `dart:io`,
throttling adds at most 100 µs of service time per
request, and four isolates give at least three times the throughput of one on a 4+ core machine. See
[bench/README.md](https://github.com/daravel-dev/daravel/blob/main/bench/README.md)
for the methodology.

## Where the time of one route goes

"This page takes 180 ms, where does it go?" At your desk, `dartisan profile`
answers that for one route:

```bash
dartisan profile GET /api/v1/chirps
```

```text
GET /api/v1/chirps takes 7.9 ms: 2.8 ms of it is the same query 25 times.

  median of 200, slowest 22.5 ms; answered 200, 253 bytes
  CPU 7.9 ms, waiting 0.0 ms

What stands out
  - The same query 25 times (2.8 ms): eager load `author` (lib/app/http/controllers/chirp_controller.dart:12).

Queries: 26 in one request, 3.1 ms
    2.8 ms    25 x  SELECT * FROM "authors" WHERE "id" = ? LIMIT ?
                    lib/app/http/controllers/chirp_controller.dart:12
   0.30 ms     1 x  SELECT * FROM "chirps" LIMIT ?
                    lib/app/http/controllers/chirp_controller.dart:11

CPU by function of your code, with what it calls (estimated from samples)
    3.9 ms   50%  ChirpController.index  lib/app/http/controllers/chirp_controller.dart:9

CPU by owner (estimated from samples)
    3.9 ms   50%  Daravel
    2.5 ms   32%  database client
   0.88 ms   11%  Dart (sockets, timers, event loop)
   0.51 ms    6%  other packages
   0.04 ms    0%  your code
   0.03 ms    0%  JSON
```

It starts your application in a process of its own, on a free port of this
machine, warms the route up, asks it 200 times one request after the other
(`--times`) and reads what the CPU did from the Dart VM. The first line is the
answer: what costs most of all that stands out, or the split into CPU and waiting
when nothing does. When a bigger part is time that nothing explains, waiting for
something that is not the database or time outside the application, that comes
first and the slowest query second. It speaks of the median answer, and is measured on the middle half of them,
so one that was exceptionally slow explains nothing here. *Waiting* is the time in
which no code of the request ran: a query to a database server, an HTTP call, a
timer. *CPU* is what the process used in the rest of the time, and for a password
hashed in another isolate. What is left, *outside the application*, is the way to
it and back, or a machine that is busy with something else: close what else is
running and ask again.

Two numbers are estimates, and the screen says so: the shares of the functions and
owners, which come from samples, and how much of the waiting was a password's
hash. Work that your code hands to an isolate of its own (`Isolate.run`) counts as
waiting, since nothing tells whose it is: a line says how much CPU the process
used meanwhile that cannot be attributed.

| Option | What it does |
|---|---|
| `--times=200` | How often the route is asked |
| `--header="Name: value"` | A header of the request (repeatable) |
| `--as=<user id>` | Asks as this user, logged in on the guard of the route |
| `--json-body='{"title": "Hi"}'` | The body of the request |
| `--json` | The report as JSON, with every query and function |
| `--force` | Asks a route that writes outside `APP_ENV=local` and `testing` |

A route that writes (`POST`, `PUT`, `PATCH`, `DELETE`) runs as often as any other,
and the command says how often before the first request. Each request runs in a
transaction of the default connection that is rolled back. What it does elsewhere
stays done each time: mail, jobs outside that database, files, another
connection, calls to other services. An application without a database, with no
connection set in the environment or in code, gets one request, unless `--times`
asks for more, and the report says that nothing was rolled back. A database that is
configured and does not answer ends the command.

- A first answer that is an error (`401`, `404`, `419`, `422`, `500`) is not
  profiled; the command says what may be missing. Later answers of another kind
  than the first (a `500` after a `200`) are counted on top of the screen, are not
  in its numbers, and make the exit code 1. A route behind the CSRF check needs the
  cookies of a session and `X-XSRF-TOKEN` as headers.
- The process answers only the requests of the command, and only for this path:
  everything else that asks its port gets a `403` and no user.
- What the command adds to a request, the look-up of the user of `--as` and the
  transaction it rolls back, is not in the numbers. It is shown when it is more
  than a tenth of the whole.
- An answer has a minute: after that the command stops the application and fails.
- An answer whose body is a stream (server-sent events, a download, a proxied one)
  is not measured: most of it is made after the route has answered. The command
  says so and fails, as it does when the user of `--as` is gone meanwhile.
- A route that ends the transaction around it with SQL of its own (`COMMIT`; on MySQL
  and MariaDB a `CREATE`, `ALTER`, `DROP` or `TRUNCATE` too) cannot be rolled back:
  the command ends with the first such request, and says that what it wrote stays.
- Rate limits do not count: the process keeps its own counters and forgets them
  before each request.
- The report shows no values of headers, no bindings of queries, and none of the
  texts and numbers written into a statement. Where a setting of the server decides
  where a text ends (a backslash before a quote, on MySQL and PostgreSQL), the rest
  of the statement is left out too. What an application says when it does not start
  is passed on as it is.
- The numbers are those of the Dart VM, as with `serve --watch`, on the database
  of your `.env`; those of the compiled server are others. For throughput and
  latency under load, measure that one, as below.
- Git Bash on Windows turns `/api/chirps` into a path of Windows: write
  `api/chirps` there.

## Your application under load

`bench/` measures the framework. `dartisan test:stress` measures your
application, running wherever you point it (local, DDEV, staging): it
finds what the application has, warms it up, sends rounds of requests over
several connections and client isolates, and reports the throughput of the
rounds (mean ± standard deviation) and the p50/p95/p99 latency.

```bash
dartisan serve                                   # in another terminal
dartisan test:stress --rounds=5 --requests=2000 --concurrency=50
dartisan test:stress --url=https://shop.ddev.site --path=/api/products
```

| Scenario | Request | Expected |
|---|---|---|
| `health` | `GET /up` | 200 |
| `ping` | `GET /api/ping` | 200 |
| `not_found` | an unknown route | 404 |
| `auth_me` | `GET /api/auth/me` with the token of a user it registers (`stress_…@example.test`) | 200 |
| `rate_limit` | failed logins for one email | 422, then 429 |
| `custom_N` | each `--path`, a `GET` unless `--method` says otherwise | 200, or `--expect` |
| your names | each scenario of `--scenario-file` | its `expect` |

Only the scenarios the application answers run; `--scenario=ping,auth_me`
picks some, by the names above and those of `--scenario-file`. Any 5xx,
request without a response or unexpected status fails the run (exit 1),
and so do `--max-p95=150` (milliseconds) and `--min-rps=500`, which makes
it a performance gate in CI. The login scenario is held to its statuses
only, since password hashing makes it slow on purpose.

A redirect is not followed, in any scenario: the 3xx is the status
measured, so a route that redirects fails the run unless its scenario
expects that status (`--expect=302`). To measure the page it leads to,
give that page's path. The probes that find the scenarios follow none
either: a `/up` that redirects leaves out `health`, with a note that gives
its status (point `--url` at the address it redirects to), and a
registration that redirects leaves out `auth_me`, with a note too. Before
1.29 GET requests followed redirects, and so did a POST answered with 303:
the page they led to was measured, and `Accept` and `Content-Type` went on
to it (`Authorization` and `Cookie` only on the same origin).

The `--path` routes take `--method`, `--header="Name: value"` (repeatable),
`--body` or `--body-file`, and `--expect=201` (repeatable or comma
separated). They send `Accept` and `Content-Type: application/json` unless a
`--header` replaces them, so a route behind authentication can be loaded
with a token of your own:

```bash
dartisan test:stress --scenario=custom_1 --path=/api/posts \
  --header="Authorization: Bearer $TOKEN"
dartisan test:stress --scenario=custom_1 --path=/api/posts --method=POST \
  --header="Authorization: Bearer $TOKEN" --body='{"title": "Hi"}' --expect=201
```

Several different requests go in a JSON file, `--scenario-file=stress.json`.
Each scenario has a `name` (at most 64 letters, digits, `_`, `.` and `-`,
not one of the names above) and a `path` starting with `/`; `method`
(`GET`), `headers`, `body` (a string is sent as written, any other JSON
value encoded), `expect` (a status or a list; `200`) and `description` are
optional. Another key is refused, so a misspelt `expect` does not pass
unnoticed; there is no weight, since every scenario runs its own rounds.
The `--header` options apply to these scenarios too, below their own
`headers`, which keeps a token out of the file; `--method`, `--body`,
`--body-file` and `--expect` apply to `--path` only, and are refused
without one:

```json
{
  "scenarios": [
    {"name": "posts_index", "path": "/api/posts"},
    {"name": "posts_store", "method": "POST", "path": "/api/posts",
     "body": {"title": "Hi"}, "expect": [201]}
  ]
}
```

```bash
dartisan test:stress --scenario-file=stress.json \
  --header="Authorization: Bearer $TOKEN"
```

Every request stays on the scheme, host and port of `--url`: a `--path` or
a file's `path` that resolves elsewhere (`//other.test/`,
`https://other.test/`) is refused, and so is a path holding a space, a
control character or a backslash. A header name is a token of at most 64
letters, digits and `` !#$%&'*+-.^_`|~ ``, a value printable ASCII or tabs;
`Content-Length` and `Transfer-Encoding` are left to the client, and a
`HEAD` request takes no body. A header without a colon, an unknown method,
a status outside 100 to 599, a missing file and a file that does not hold
this are refused too (exit 64), all before any request. The message names
the option, the scenario and the field, never a header's value, and names
a header, a key or a scenario by its position unless its name passes the
rules above.

`--json=report.json` keeps the results, the target, and the method, path,
expected statuses and headers of each scenario; not the bodies. Only the
values of `Accept`, `Accept-Encoding`, `Accept-Language`, `Content-Type`
and `User-Agent` are written; every other header's value, `Authorization`
and `Cookie` among them, is `[redacted]`, and the terminal output never
shows a header's value.
`--export-public=benchmarks.json` writes what may be published: statistics
by scenario, statuses by class (`2xx`, `4xx`), the settings, and the
operating system, CPU count and Dart and Daravel versions. It is built from
a list of allowed fields, so the URL, host and port, tokens, the synthetic
user, the `--path` routes, and the paths, headers and bodies of
`--scenario-file` cannot reach it; the names of its scenarios do, so give
them names you can publish. Before you publish a number, say what produced
it: the machine, whether the load generator shared it, and how many
rounds.

These numbers are one server's: the coordinator behind throttles, locks and
the `process` cache runs in the same process. Behind several replicas those
stores are of the `cluster` scope (`daravel_redis` or the database, see
[Architecture](architecture.md)), and each call to them costs a network
round trip that this benchmark does not measure.

## Models and resources in a response

Return models, collections, paginators and `JsonResource`s as they are:

```dart
router.get('/chirps', (_) => Chirp.query().with_(['author']).paginate());
```

A model that is returned writes its JSON into the response without building
the map of `toJson()` first, and the JSON is the same. `hidden`, `visible`,
`appends`, casts and accessors all apply. Three things are worth knowing on a
route that answers often:

- **Calling `toJson()` yourself builds the map after all.** Return the model
  or the page, not `model.toJson()`.
- **A model class that overrides `toJson` or `getAttr` is written through
  them**, so your code always counts. It costs what the map costs. `hidden`,
  `appends` or a `JsonResource` often do the same job for less.
- **An accessor may run twice when a model cannot be written.** If one throws,
  or gives a value JSON has no form for, the model is written again through
  its `toJson()`, for the error you would get from it. The accessors before
  the failing one then run a second time. An accessor should only work a
  value out: do not count, send or save in one.

## Against Laravel

Both engines of Daravel against Laravel 12 (Octane and classic), Laravel Go
and Laravel Rust on the same scenarios, with the method, the results and how
to reproduce them, are on a page of their own: [Benchmarks](benchmarks.md).
