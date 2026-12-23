# The Redis queue, as a model

`Queue.tla` is a TLA+ model of one job on the Redis queue: two workers, the
Horizon master that hands the job of a dead worker back, `queue:retry`, and the
`failed_jobs` table in a database of its own. Every step is one Redis script,
one SQL statement or one transaction of the code, and names the function it
stands for. TLC tries every order of those steps, with a crash or a lost reply
after any of them, within the bounds below.

It is a drawing of the code, made by hand. What TLC says holds for the
drawing, within the bounds. Whoever changes one of the functions it names
changes the model as well.

## Running it

```sh
./check.sh                  # Control.cfg: what the queue promises
./check.sh Mixed            # the same beside a worker of 1.32
./check.sh Live             # every job ends: done, or in failed_jobs
./check.sh RetryAtMostOnce  # one property, with a shortest trace if broken
./mutants.sh                # each guard is taken out once and must be missed
```

Java 11 or later is needed. `TLA2TOOLS` names a `tla2tools.jar` you have;
without it `check.sh` loads release v1.7.4 once into the user's cache. Either
way its checksum must be a known one. `TLC_WORKERS` (4), `TLC_HEAP` (6g) and
`TLC_TIMEOUT` (465s) can be set. No test suite and no CI job runs any of this.

## Bounds, states, time

Two retry commands, except for `Three`. Each worker has any number of tries
from one to the bound, not always the same as the other's.

| Configuration | Workers | Reservations | Tries | Distinct states | Depth | Time (cores) |
| --- | --- | --- | --- | --- | --- | --- |
| `Control` | 2 | 3 | 1 to 3 | 731,952 | 30 | 6 s (6) |
| `Mixed` | 2, one of 1.32 | 3 | 1 to 3, the same | 228,050 | | 2 s (6) |
| `Three`, one retry | 3 | 3 | 1 to 2 | 870,714 | 27 | 11 s (3) |
| `Four` | 2 | 4 | 1 to 2 | 2,220,442 | 37 | 20 s (3) |
| `Live` | 2 | 3 | 1 to 3 | 731,952 | 30 | 53 s (2) |

`mutants.sh`: 16 mutants, 25 s on 8 cores.

## What holds, within those bounds

- `NoLoss`: the job is in the queue, in `failed_jobs`, or done.
- `Settled`: when nobody is at work on it, a record is that of a job that
  failed for good. The exceptions are below.
- `OwnerDeletes`, `OwnerReleases`, `OwnerExtends`, `OwnReport`: no worker, and
  no master for it, touches a reservation that is not its own, also after the
  job was retried with the same id and has as many attempts again.
- `SingleWinner`: one worker removes a job, once for each time it was queued.
- `SingleFailure`, `NoFalseFailure`: `JobFailed` comes once, and not for a job
  that was done.
- `Guarded`: no script acts on a job with other attempts than the caller's.
- `Ends` (`Live`): with workers that go on, every job ends.

`Mixed` leaves out what the worker of 1.32 does wrong itself, which it goes on
doing until it is replaced: it deletes the earlier record before it writes the
new one, ignores a refused removal, and knows a reservation by its attempts.

## What we do not promise

TLC gives a trace for each of the first five.

- `SingleSuccess` (8 steps): a job that runs past `retry_after` runs twice, and
  both workers may send `JobProcessed`. The guide says so.
- `NoLateSuccess` (9): the same for a job that the other worker has failed. Who
  finds the job gone as it is done cannot tell why.
- `OwnerRecords` (5): between the question and the record another worker can
  take the job, so the record of a worker that lost it is there for a moment.
- `RetryAtMostOnce` (13): `queue:retry` pushes the job, the reply or the
  commit is lost, and the record stays. When the job has run by the next
  retry, it is pushed again.
- `RetryAtLeastOnce` (16): a retry that finds its job queued, and never run
  since, takes the record away and pushes nothing. Two records, one run.
- A record stays though its writer lost the job (`mark` in the model): when the
  writer dies before it can take it back, or on the last try, when the job can
  only fail again.
- Beside workers of 1.32, a record that is taken back can be the one such a
  worker counts on, and the job is lost. It takes a worker that is held up in
  that one `DELETE` while the job is reserved twice more, or a worker of 1.32
  that allows fewer tries (`--tries`) than the one that takes back. Neither can
  happen once all workers are of this version.

## What it does not say

- Nothing about a job queue with its `failed_jobs` in the same database: there
  one transaction holds both.
- Nothing about several jobs, their order, batches, chains, unique locks,
  `retryUntil`, `queue:clear`, or a quarantine by the Horizon master, which
  goes the way of a failing worker.
- A script is one step. How the list and the stream engine do that step is for
  the tests (`queue_races_test.dart`, `queue_reservation_test.dart`), which
  play the traces against a real Redis.
- Redis keeps what it has acknowledged. A failover that loses writes, or an
  evicted key, is not in the model.
- An identity (`reservation`) is taken to be unique. It is a random number of
  the isolate and a counter.
- `FailureRecord.write` gives up after three rounds; the model goes on.
