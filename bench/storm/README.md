# The storm: does a Daravel server stand?

`daravel_test`'s storm kit ([Testing](../../docs/guide/testing.md)) breaks
things inside one process. This is the proof from outside: the server compiled
as in production (`dart build cli`), a database and Redis beside it, and a load
generator that does not wait for the server.

```bash
bench/storm/storm.sh                                  # scenes 1, 3, 4, 2 on both engines, about 35 minutes
bench/storm/storm.sh --scenes 5 --soak-minutes 30     # half an hour of mixed load for each engine
bench/storm/storm.sh --engine io --scenes 1 --server-cpus 0,1 --db-cpus 2 --load-cpus 3
bench/storm/storm.sh --db mysql --rate 2000           # what the server can do is known: no capacity test
bench/storm/storm.sh --help
```

It needs Docker and bash, nothing else: the server, the driver
(`driver.py`) and the load generator (`storm.c`) run in one container, which is
also where they are built. The first run downloads the images (`dart:3.14.2`
with gcc and python3 added, `postgres:16` or `mysql:8.4`, `redis:7`,
`haproxy:3.2-alpine` for scene 4) and the packages. Exit code 0: every promise held; 1: one did not; 2: the run says
nothing (it failed, or the generator could not keep up).

All containers share a network namespace that has only a loopback
(`docker run --network none`, the others join it). No connection of the storm
reaches the machine, its firewall or its connection table, and no port is
published.

## What runs

- **The application** (`app/`): login by session and by JWT (bcrypt, cost 12),
  `GET /api/notes/7`, a page of 50 with their authors, `/me` behind a session
  and behind a JWT, a write in a transaction, an upload of 64 KB, a queued job
  (database queue, embedded worker), a WebSocket echo. Sessions, cache and
  rate limits are in Redis. One HTTP isolate for each core of `--server-cpus`,
  every other setting as the framework has it with `APP_ENV=production`,
  plus `HTTP_CANCEL_ON_TIMEOUT=enforce`, which `dartisan new` writes, and
  without the access log.
- **The mix**: 45 % read, 17 % write, 10 % page, 10 % `/me` with each guard,
  4 % jobs, 3 % uploads, 0.1 % logins.
- **The arrivals** come at a constant rate whatever the server does (an open
  loop). A request takes an idle connection or opens one, up to 20,000; it is
  not retried. Its latency counts from the moment it was due. "Without an
  answer" are requests whose connection was cut, refused or not to be had, and
  those that waited 15 s (45 s in scene 3).
- **What the server can do** (1x) is measured first: 64 clients that never
  pause. Scenes 2 to 5 run at half of it.
- **Every write** carries a number of its own. The generator writes down what
  became of each, and after every scene the numbers are compared with the rows
  of the database (scene 6). The column has no unique index, so a write that
  ran twice shows.

## The promises

| Scene | What happens | Promise |
|---|---|---|
| 1 | arrivals at 1, 2, 5 and 10 times what the server can do, 20 s each | at 5x and 10x at least 80 % of the best throughput goes on as good answers; whatever is not answered well is a `503` with `Retry-After`, p99 under 1 s; p99 of the accepted under 2 s (four times the queue delay the server allows itself); memory under 1 GB; 10 s later half the load is served as before the storm |
| 2 | 10,000 idle connections (5,000 of them WebSockets on `dart:io`), then 200 slow readers and 200 slow senders | normal traffic beside them is as before, all of them are still open after 35 s, every WebSocket echoes, the files are closed afterwards |
| 3 | the database stopped for 20 s, frozen (`docker pause`) for 20 s, 500 ms slower for 20 s; Redis stopped, Redis frozen | no request hangs (none over 32 s: `HTTP_REQUEST_TIMEOUT` is 30 s), `/up/ready` says so while it lasts, `/up` stays `200`, within 5 s after it `/up/ready` is `200` again, and the load is served as before by the same process |
| 4 | an isolate killed under load; a new process on the same port, then `SIGTERM` to the old one; the documented swap (`APP_PROCESSES`, `SIGHUP`) behind HAProxy | no accepted request is lost; the old process ends with exit code 0 |
| 5 | 30 minutes of the mix | memory, open files and database connections do not grow |
| 6 | after every scene | every write answered with success is in the database exactly once; every job answered with success ran |

"As before": p50 within 1.25 times + 2 ms, p99 within 1.5 times + 20 ms,
nothing refused.

## Results, 23 December 2026

Commit 1cccc1556 (branch fast-query-133), PostgreSQL 16, two isolates on cores
12-13, database and Redis on 14, generator on 15 of a shared 48-core machine
with a load average of 28 to 63 from other work; the four cores themselves were
2 to 7 % busy before the start. Read the numbers as "holds or not", not as a
speed record.

That run ended with exit code 2 ("not valid") although the generator was never
more than 6 ms late: the check looked at the generator's processor time, and it
spins. It now looks at how late requests were sent. No number was changed.

### Scene 1

| Arrivals | native | dart:io |
|---|---|---|
| what it can do (64 clients) | 4,117/s, p99 53 ms | 4,032/s, p99 54 ms |
| half of it, before | p50 0.41, p99 10.3 ms | p50 0.42, p99 8.4 ms |
| 1x | 3,866/s good, p99 810 ms; 5,027 refused | 3,151/s good, p99 1.42 s; 17,612 refused, 1 cut |
| 2x | 3,728/s good, p99 1.38 s; all others refused, p99 30 ms | 2,663/s good, p99 8.96 s; refusals p99 4.58 s; 2,044 without an answer |
| 5x | 3,094/s good (75 %), p99 2.59 s; all others refused, p99 60 ms; 415 MB | 2,912/s good (72 %), p99 14.5 s; refusals p99 3.0 s; 227,592 without an answer; 315 MB |
| 10x | 3,129/s good (76 %), p99 9.42 s; refusals p99 609 ms; 59,630 without an answer; 970 MB | 2,929/s good (73 %), p99 14.5 s; refusals p99 3.88 s; 631,617 without an answer; 371 MB |
| half the load, 10 s after 5x / 10x | p99 12.0 / 10.8 ms, nothing refused | p99 12.4 / 12.6 ms, nothing refused |
| writes answered with success (scene 6) | 95,890: none missing, none twice | 84,988: none missing, none twice |
| jobs answered with success | 19,016: all ran, none twice | 16,934: all ran, none twice |

Held: recovery, memory, refusals with `503` and `Retry-After` on native up to
5x, every write once. **Broken**: 80 % of the throughput at 5x and 10x (72 to
76 %), p99 of the accepted (both engines at 5x and 10x, `dart:io` from 2x), and on `dart:io`
the refusal itself: from 2x on, thousands of requests get no answer at all.

### Scene 3

2,000 arrivals a second for 40 s, the fault from second 10 to 30. "Answers"
counts the whole 40 s. `/up` answered `200` in every probe of every fault, and
the server was never restarted.

| Fault | | native | dart:io |
|---|---|---|---|
| database stopped | answers | 38,959 good, 41,041 `500`; longest 0.4 s | 37,040 good, 42,960 `500`; longest 0.3 s |
| | `/up/ready` | `503` in 85 of 85 probes, `200` again after 0.9 s | `503` in 85 of 85, `200` again after 0.8 s |
| database frozen | answers | 49,227 good, 30,400 `503`, **373 none**; longest 24.9 s | 47,133 good, 32,561 `503`, **306 none**; longest 26.1 s |
| | `/up/ready` | `503` in 56 of 56, `200` again after 4.1 s | `503` in 54 of 54, `200` again after 3.2 s |
| each query 500 ms slower | answers | 50,132 good, 29,579 `503`, **289 none**; longest 23.4 s | 46,604 good, 33,396 `503`; longest 24.8 s |
| Redis stopped | answers | 60,301 good, 19,699 `503` (p99 2.7 ms) | 61,560 good, 18,440 `503` (p99 3 ms) |
| | `/up/ready` | `503` in 85 of 85, `200` again after 1.0 s | `503` in 85 of 85, `200` again after 0.4 s |
| Redis frozen | answers | 62,837 good, 17,163 `503`; longest 2.1 s | 62,640 good, 17,360 `503`; longest 2.0 s |
| | `/up/ready` | `503` in 53 of 53, `200` again after 0.2 s | `503` in 28 of 28, `200` again after 0.1 s |
| writes answered with success, all five | | 94,248: none missing, none twice | 92,624: none missing, none twice |
| jobs answered with success | | 18,569: all ran, none twice | 18,587: all ran, none twice |

Five seconds after the load the latency was as before in nine of the ten
runs. The tenth, `dart:io` after the frozen database, had a p99 of 209 ms
against 119 ms before it, over the limit of 199 ms; both are far above the
15 to 50 ms of the other runs (see "What was run again" below).

Held: health tells the truth, everything comes back by itself, no write is
wrong. **Broken**: with a database that is frozen or slow, the server holds
every request for 10 s instead of refusing it, until the 20,000 connections the
generator may open are all waiting (finding 3).

### Scene 4

2,000 arrivals a second for 30 s.

| | | native | dart:io |
|---|---|---|---|
| an isolate killed | the server | ends with exit code 1 after 1.1 s, started again 2 s later | replaces the isolate, serves on |
| | requests lost | **5,967** of 60,000: 1,690 on connections that were cut, 4,277 refused while nothing listened | **23** of 60,000, all on connections of that isolate |
| new process on the same port | can it listen beside the old one | **no**, `AddressInUse` | **no**, `Address already in use` |
| | requests lost in a stop and a start instead | **1,823**: 1,788 refused in the gap of 0.9 s, 35 accepted and cut | **1,794**, all refused in the gap of 0.9 s, none that was accepted |
| | old process | exit code 0 after 1.1 s | exit code 0 after 0.9 s |
| swap (`APP_PROCESSES=2`, `SIGHUP`) behind HAProxy | requests lost | none of 60,000; swapped in 3.1 s | none of 60,000; swapped in 2.9 s |
| writes / jobs answered with success, all three | | 50,867 / 10,238: all there once | 51,697 / 10,443: all there once |

"Lost" counts every request without a whole answer, also those that found no
listening server; the promise is about the accepted ones, and is broken by the
killed isolate on both engines and by the restart on native.

### Scene 2

2,000 arrivals a second beside 10,000 connections, opened at 1,000 a second.
The cores were not quiet for `dart:io`: other work of this machine kept them 32 to 57 %
busy before the run shown here, and 100 % before the second one (1,784 MB, p99
beside them 4,972 ms, 108 without an answer). In the first run the generator
counted an echo that came in two pieces as none; that was its mistake and is
corrected, so the echoes are from the second.

| | native | dart:io |
|---|---|---|
| what was held | 10,000 idle HTTP connections; a WebSocket handshake is answered `501` (documented) | 5,000 WebSockets and 5,000 idle HTTP connections |
| still open after 35 s | 10,000 | 10,000 |
| WebSockets that echo at the end | not served | 5,000 of 5,000, in 200 ms (second run) |
| memory, before / with 10,000 open | 107 / 131 MB | 110 / 257 MB |
| highest memory with 200 slow readers of 8 MB and 200 slow senders | 668 MB | **1,796 MB** |
| normal traffic, before / beside all of them | p99 26 / 22 ms, nothing refused | p99 36 / **2,337 ms**, 26 of 40,000 **without an answer**; all of it in the first 3 s, while the 200 answers of 8 MB were made |
| open files 10 s after they left | 54 (91 before) | 38 (38 before) |
| writes / jobs answered with success | 14,286 / 2,831: all there once | 14,102 / 2,808: all there once |

### Scene 5

30 minutes at 600 arrivals a second, both engines at the same time on the same
four cores, which were 75 to 87 % busy before the start; the MySQL run below and a
build ran beside the first nine minutes. All six promises held on both.

| | native | dart:io |
|---|---|---|
| normal traffic | 600/s good, p50 0.91, p99 17.6, longest 1,598 ms; nothing refused, nothing without an answer | 600/s good, p50 0.85, p99 18.8, longest 1,733 ms; nothing refused, nothing without an answer |
| memory by tenth, MB | 104 107 109 111 109 110 111 111 111 111 | 107 112 114 115 114 113 113 113 114 113 |
| open files, minutes 5 to 15 / last third | 90 / 87 | 90 / 80 |
| database connections, the same | 22 / 22 | 22 / 22 |
| writes / jobs answered with success | 220,316 / 43,928: all there once | 220,316 / 43,928: all there once |

The numbers of writes are equal because both generators draw the same requests
from the same seed. Half an hour does not show a leak that needs a day.

### MySQL

A short run of two faults of scene 3 with `--db mysql --rate 800` (400 arrivals
a second), beside the soak of scene 5 and other work: the cores were 80 to 89 %
busy before native and 100 % before `dart:io`. 25 of 26 promises held.

| Fault | | native | dart:io |
|---|---|---|---|
| database stopped | answers | 5,991 good, 10,009 `500`; longest 0.4 s | 5,671 good, 10,329 `500`; longest 1.2 s |
| | `/up/ready` | `503` in 84 of 84, `200` again after 1.7 s | `503` in 84 of 84, `200` again after 1.7 s |
| each query 500 ms slower | answers | 9,376 good, 6,624 `503`; longest 21.3 s | 9,565 good, 6,435 `503`; longest 21.2 s |
| | `/up/ready` | `200` again after 3.8 s | `200` again after **6.0 s** (limit 5 s) |
| writes / jobs answered with success, both | | 7,035 / 1,409: all there once | 7,081 / 1,395: all there once |

Run again after the soak, the server's cores 21 to 28 % busy, `/up/ready` of `dart:io` with the slow
database came back after 4.9 s and all promises held: it is at the limit, not
safely under it.
Scenes 1, 2, 4 and 5 were not run on MySQL.

### After finding 4: the database stopped, again

Commit 3f54507d9 (branch db-outage-133), the same scene, arrivals and cores for
each part, on cores 8-11 this time. Before the start the server's cores were 4 and
7 % busy with other work for native and 21 to 72 % for `dart:io` (PostgreSQL), and
33 to 40 % for MySQL.

| Database stopped for 20 s | | native | dart:io |
|---|---|---|---|
| PostgreSQL, 2,000 a second | answers before | 38,959 good, 41,041 `500` | 37,040 good, 42,960 `500` |
| | answers now | 37,323 good, 42,677 `503`, no `500`; longest 0.7 s | 38,318 good, 41,682 `503`, no `500`; longest 0.4 s |
| | log of the server before / now | 204 MB / **28 KB** | 256 MB / **28 KB** |
| | `/up/ready` | `503` in 84 of 84, `200` again after 0.2 s | `503` in 84 of 84, `200` again after 0.5 s |
| MySQL, 400 a second | answers before | 5,991 good, 10,009 `500` | 5,671 good, 10,329 `500` |
| | answers now | 6,016 good, 9,984 `503`, no `500` | 6,134 good, 9,866 `503`, no `500` |
| | log of the server now (before: not written down) | 28 KB | 41 KB |

Every `503` had its `Retry-After`. The log names the server's own error
(`57P01`, then the refused connection), one line a second for each isolate with the
number of the others.

**With the rule that a write that may have happened is a `500`** (commit
8653ce0d1, native, cores 27 to 35 % busy with other work before the start):

| Database stopped for 20 s | good | `503` | `500` | writes answered with an error | of them in the database |
|---|---|---|---|---|---|
| PostgreSQL, 2,000 a second | 37,526 | 42,474 | **0** | 8,691 | 0 |
| MySQL, 400 a second | 5,964 | 10,036 | **0** | 2,064 | 0 |

A server that is stopped in order ends each statement with an error of its own
(`57P01`, 1053), so none was in doubt, though the load writes outside a
transaction too (`/uploads`). A `500` is left for a write whose connection goes
without a word: a crash, a killed session of MySQL, a cut network. The storm has
no such fault; `database_outage_test.dart` cuts the connection under the
statement. The log was 22 KB for each. All seven promises held on both.

Two promises broke once each on `dart:io` with PostgreSQL:

- In the run of the table, p99 5 s after the load was 211 ms against 80 ms before
  it, and the kernel's listen queue overflowed 340 times (finding 1). Run again it
  held: 28 ms against 46 ms, 38,423 good, 41,577 `503`, a log of 31 KB.
- In that second run, one job of 3,501 that was answered with success did not run
  to its end. It ran when the database stopped, and its job class has one attempt
  (`tries`): that was lost with the connection, and the worker recorded the job in
  `failed_jobs` after `retry_after`. A job that must survive this needs a second
  attempt.

### What was run again

- `dart:io` with the frozen database, on cores 12 to 20 % busy: the same result,
  not chance. 448 without an answer (all of them found 20,000 clients
  waiting), `/up/ready` `200` again after 6.7 s, and p99 5 s after the load 337 ms
  against 164 ms before. So on `dart:io` "as before after 5 s" does not hold
  after this fault; how much longer it takes was not measured.
- Scene 2 on `dart:io`: see there.

### Where it ran

Every container shares the network of one container that was started with
`--network none`: it has only `lo`, no published port, and its own
connection table, which had no entry when it was read during the soak. The table of the
host, which production uses, had 3,206 to 25,308 entries in scenes 1 to 4 and
up to 40,169 during the soak; the difference is other work of the machine.

## Findings

Nothing in `packages/*/lib` was changed. Line numbers are those of 1cccc1556.

1. **`dart:io` drops new connections in the kernel: its listen queue holds 128.**
   `packages/daravel/lib/src/http/graceful_server_socket.dart:36` binds without
   `backlog:`, and Dart then listens with 128 (measured: the queue in
   `/proc/net/tcp` stands at 128 while `net.core.somaxconn` is 4096). A SYN that
   finds it full is dropped, and the client tries again after 1, 3 and 7 s:
   no `503`, no log line, no metric. The native engine had an empty queue there.
   Reproduction: `storm.sh --engine io --scenes 1 --storms 2 --rate 4000`.
   Tried in a copy, the same build with `backlog: 4096`:

   | 8,000 arrivals/s | as it is | `backlog: 4096` |
   |---|---|---|
   | connections dropped by the kernel | 162,413 | 1,791 |
   | requests without an answer | 4,525 | 0 |
   | p99 accepted / refused | 14.7 / 5.5 s | 4.4 / 2.4 s |

   Proposal: pass `backlog: 4096` (the kernel caps it at `somaxconn`), and say in
   the deployment guide that a proxy has to limit connections in front of
   `dart:io`: at 20,000 arrivals/s the larger queue filled as well (268,833
   without an answer), because two isolates answer some 4,500 to 7,000 requests a second,
   refusals included.

2. **The accepted wait for much longer than `HTTP_MAX_QUEUE_DELAY` (500 ms), and
   longer the more arrive**: p99 0.8, 1.4, 2.6 and 9.4 s at 1x, 2x, 5x and 10x on
   native. A request is let in or refused by what the line was, not by what it
   is: `concurrency_controller.dart:229` takes the shortest line of a 50 ms
   window, `:154` the smaller of the last two windows, and one connection for
   each request in line, where the page needs three queries. With a number in
   `HTTP_MAX_CONCURRENCY`, `server_engine.dart:2975` looks at how long the
   *first* in line has waited, and at 10,000 arrivals a second for each
   isolate some 5,000 can be behind it by then (`HTTP_MAX_CONCURRENCY=40`: p99
   4.0 s, on cores that were 80 % busy already). That is read from the code and fits the
   numbers; it is not proven by a changed build. Reproduction: `storm.sh --engine
   native --scenes 1 --storms 5 --rate 4000`. Proposal: decide at the door with
   the line of that moment, `(waiting + 1) / requests finished a second >
   HTTP_MAX_QUEUE_DELAY`. Until then `HTTP_MAX_IN_FLIGHT` bounds the line:
   with 200 for each isolate native had at 5x a p99 of 466 ms instead of
   2.6 s and 161 MB instead of 415 MB, with nothing left unanswered, although
   the cores were 84 to 90 % busy with other work. On `dart:io` it changed nothing at 5x (p99 14.4 s,
   265,843 without an answer): there the queue is in front of the engine
   (finding 1).

3. **A database that hands out no connection is not seen as a queue.**
   `server_engine.dart:1361` (`recordPoolWait`) hears of a wait when it is
   *over*; with a frozen database none ends, `:1381` reads fewer than two waits
   as no queue, and every request waits for `DB_CONNECT_TIMEOUT` (10 s) before it
   gets its `503`. At 2,000/s that is 20,000 requests held at once. The guide
   says so for a slow pool ("below about 20 checkouts a second per worker the
   signal is not used"), not that it holds for a frozen one. Reproduction:
   `storm.sh --engine io --scenes 3 --faults db-frozen --rate 4000`. With
   `--server-env HTTP_MAX_IN_FLIGHT=200` every promise of the scene held (0
   without an answer). Proposal: count the age of the oldest wait still going on
   as a wait of the current window.

4. *(Corrected on branch db-outage-133: `503` with `Retry-After` and one line a
   second for each isolate, see "After finding 4" below.)*
   **A stopped database is answered `500`, and each answer writes a stack trace.**
   41,041 and 42,960 requests in 20 s gave 204 MB (native) and 256 MB (`dart:io`)
   of log, 10 to 13 MB a second: an hour at this rate is about 40 GB. Redis down is a `503` with
   `Retry-After` and one line a second with `suppressed`:
   `packages/daravel/lib/src/foundation/application.dart:169` registers only
   `CacheUnreachableException` as `unavailable`, and
   `exception_handler.dart:367` therefore treats a refused connection to the
   database (`QueryException` around a `SocketException`, or `57P01`, `57P03`) as an error of
   the application. Reproduction: `storm.sh --scenes 3 --faults db-stopped
   --rate 4000`, then look at the size of `results/*-server-*.log`. Proposal: a
   type for "the database cannot be reached", registered there too.

5. *(The guide is corrected: "Deploying without a gap" in
   `docs/guide/deployment.md` shows `APP_PROCESSES` with `SIGHUP` behind HAProxy.)*
   **A second process cannot listen on the port of the first.** Both engines end
   with `Address already in use`. `docs/guide/deployment.md:1635` said that `serve` binds
   with `SO_REUSEPORT` and a new server starts beside the old one; Dart 3.14.2's
   `shared: true` shares a socket inside one process only (two `dart` processes
   with `ServerSocket.bind(..., shared: true)` show it). So a plain restart has a
   gap. Proposal: correct the guide; for the new server use `APP_PROCESSES`
   with `SIGHUP` behind a proxy, which lost nothing here.

6. *(The guide says so now, "What a lost isolate costs"; the engines are as they
   were.)* **A killed isolate takes its requests with it.** On `dart:io` 23 of 60,000 requests, on native 1,690 and the 4,277 that found nobody listening. No code can
   answer for an isolate that is gone; a proxy that retries `GET` hides most of
   it. On native the whole server ends (`supervisor.dart:856`, documented) and
   every connection until the service manager has started it again is refused.
   Proposal: on native run `APP_PROCESSES=2` or more, so that one process
   stays.

7. **At 5x and 10x 72 to 76 % of the best throughput remain, not 80 %.** Each
   refusal costs CPU of the same two cores: on native 17,500 refusals a second
   took the room of about 1,000 good answers. Proposal: limit the rate in the
   proxy; there is nothing obviously wasteful to point at in the refusal itself.

8. *(The guide says so now, "Large answers and slow readers" in
   `docs/guide/responses.md`; the engines are as they were.)* **200 slow readers of an 8 MB answer held 1.8 GB on `dart:io`** (668 MB on native):
   `Response.text` keeps each body whole in memory until its client has read it.
   While the 200 bodies were made, other requests waited up to 2.9 s. Without the
   slow readers the memory was 317 MB. Large answers belong in a stream or a
   file; the guide could say what a slow reader costs.

Not explained: on `dart:io` at 2x and more, 500 to 1,300 uploads whose connection
was cut without the `503` they were due (`_shedRequest`, `server_engine.dart:1621`);
none was cut on native below 10x.
