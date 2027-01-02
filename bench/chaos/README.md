# The whole system while its parts die

A compiled application with everything beside it (two server processes of two
isolates, a queue worker, two schedulers, PostgreSQL and Redis) serves clients,
and chance kills, stops and freezes its parts. Afterwards a judge asks whether
what the clients were told is what was written down.

```bash
# On Linux (Debian), not as root, from the root of the repository:
bash bench/chaos/run.sh /tmp/chaos --seed=1 --seconds=240
# Several runs, one build:
bash bench/chaos/run.sh /tmp/chaos --acts=pg-kill --settle -- --acts=swap --settle
```

`run.sh` builds `app/server.dart` once for each state of its sources, and
`servers.sh` unpacks PostgreSQL and Valkey from the packages of the system: as
processes of the run they can be killed and frozen without Docker. A run needs
about 1.5 GB of memory. It ends at once when another program listens on one of its
ports (8100 to 8103, 54329, 63799). Its exit code is 1 when the judge says no; `--out=FOLDER`
then keeps its history (`history.jsonl`, each request and each act), the logs
and the report. `dart run bench/chaos/chaos.dart` without options lists them.

## What runs

| | |
|---|---|
| `POST /transfers` | moves an amount between two of twenty accounts in a transaction, `idempotent()` |
| `POST /orders` | writes an order and dispatches, after the commit, the unique job that books it (twice) and one that counts a mail; a tenth is undone after the dispatch |
| `GET /accounts/<id>` | `Cache.remember` for 3 s, forgotten by each transfer |
| the schedule | one row for each minute, `onOneServer()`; every ten seconds the orders without a booking are dispatched again |
| the clients | repeat a request with its key until somebody says what became of it; one write in thirty goes away before its answer |
| who restarts | what systemd does for the units of the [deployment guide](../../docs/guide/deployment.md#vps-with-systemd-and-caddy): what is left of the group is stopped, and after `RestartSec=2` the program starts again |

## The acts (`--acts`)

| | |
|---|---|
| `worker-kill`, `supervisor-kill`, `server-kill` | `kill -9` of one server process, of their supervisor, of all |
| `server-term`, `queue-term` | `SIGTERM` to all of a unit, which starts again |
| `swap` | `serve:swap` to the same build |
| `queue-kill`, `scheduler-kill` | `kill -9` of the worker, of one scheduler |
| `pg-kill`, `pg-restart`, `pg-terminate`, `pg-freeze` | `kill -9` and a start up to 3 s later, a restart in order, `pg_terminate_backend` of every connection, 1 to 8 s without an answer |
| `redis-kill`, `redis-clients`, `redis-freeze` | `kill -9` and a start up to 3 s later (with `--redis-file` it keeps its append-only file), `CLIENT KILL TYPE normal`, 1 to 8 s without an answer |
| `log-full` | the file system of the log folder (`/dev/shm`) is full for 2 to 6 s; left out, and the run says so, when it has 256 MB or more, for then others use it too |

## What the judge asks

- A transfer or an order that was told is there, with its key; none is there
  that nobody sent or that was undone; each transfer is the one
  that was asked for, and the balances, also those that were read, are those of
  the transfers.
- One key has one row. Two are reported as `may` when a process ended, or a
  store was away, during a request of that key that had no good answer: that is what
  [the guide](../../docs/guide/routing.md#safe-retries) says of `idempotent()`.
  With `--unique-key`, what it says for money, two are never allowed.
- Each order has one booking, and its job ran once; one that was told at once
  has its mail. No job has run for an order that is not there. Nothing is in
  `failed_jobs`, and the queue runs empty.
- A read that began after a write was told shows that write, or an older
  balance for no longer than the time of the cache.
- One row for each minute of the scheduler.
- No request takes longer than the timeout of the server. Ten seconds after the
  last act every endpoint is asked nine times, and each answer has the status of a
  system that is well and comes within 200 ms, all of them within 30 s. Memory,
  open files and connections are back to what they were.
- The log has no line a hundred times, and no stack trace but, fewer than sixty
  times, where the line names the store that is away.

A line that begins with `NO` is a promise that did not hold; `may` is an
exception that the guide names, with its place. `--plant=FAULTS` breaks the
application on purpose, to see that the judge sees it. `test/chaos_judge_test.dart`
holds each rule on a small history.

A machine that stands still for some seconds, as a busy laptop does, shows as a
slow act; when it is longer than the timeout of a job, that job runs twice and is
a `NO` without an act. All requests in flight then end within the same
milliseconds, and the log of the worker says `timed out and can run again`.

It does not see a power failure (PostgreSQL runs without `fsync` here), a
network that loses packets in one direction, or a clock that is set.
