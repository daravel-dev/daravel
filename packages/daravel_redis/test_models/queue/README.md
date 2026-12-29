# The Redis queue, as a model

`Queue.tla` is a TLA+ model of one job on the Redis queue: two workers, the
Horizon master that hands the job of a dead worker back, `queue:retry`, and the
`failed_jobs` table in a database of its own. Every step is one Redis script,
one SQL statement or one transaction of the code, and names the function it
stands for. TLC tries every order of those steps, with a crash of a worker
after any of them and a lost reply of a pop, of a retry's push or of a removal,
within the bounds below.

It is a drawing of the code, made by hand. What TLC says holds for the
drawing, within the bounds. Whoever changes one of the functions it names
changes the model as well.

`stamps.txt` names the code of each step, with a hash of it. When that code
changes, `dart run tool/models.dart --check` (CI) is red and names the step:
look whether it still does what the code does, change the model if not, run
`./check.sh`, then `--stamp=queue`. A function that a listed one calls has a
line of its own: a new one needs it too. A stamp says that somebody looked, not
that the two agree. (`test_models/pool` in daravel is of the other kind: it
runs the code itself.)

## Running it

```sh
./check.sh                  # Control.cfg: what the queue promises
./check.sh Mixed            # the same beside a worker of 1.32
./check.sh Live             # every job ends: done, or in failed_jobs
./check.sh Lost             # the reply to a removal is lost
./check.sh Outage           # and so is what the worker asks after that
./check.sh RetryAtMostOnce  # one property, with a shortest trace if broken
./check.sh SingleFailure Lost  # the same, where that reply can be lost
./mutants.sh                # each guard is taken out once and must be missed
```

Java 11 or later is needed. `TLA2TOOLS` names a `tla2tools.jar` you have;
without it `check.sh` loads release v1.7.4 once into the user's cache. Either
way its checksum must be a known one. `TLC_WORKERS` (4), `TLC_HEAP` (6g) and
`TLC_TIMEOUT` (465s) can be set.
`TLC_FP` (27) says with which of its 131 functions TLC makes a fingerprint of a
state. With a fixed one, two states that it takes for one are one in every run:
give another now and then.
`.github/workflows/models.yml` runs every
configuration and `mutants.sh` each week, and for a pull request that changes a
file here. No test suite does; one runs `QueueTrace.tla`, see
[below](#are-real-runs-in-it).

## Bounds, states, time

Two retry commands, except for `Three`. Each worker has any number of tries
from one to the bound, not always the same as the other's.

| Configuration | Workers | Reservations | Tries | Distinct states | Depth | Time (cores) |
| --- | --- | --- | --- | --- | --- | --- |
| `Control` | 2 | 3 | 1 to 3 | 927,108 | 32 | 6 s (6) |
| `Mixed` | 2, one of 1.32 | 3 | 1 to 3, the same | 305,665 | | 2 s (6) |
| `Three`, one retry | 3 | 3 | 1 to 2 | 1,060,424 | 28 | 11 s (3) |
| `Four` | 2 | 4 | 1 to 2 | 3,040,701 | 39 | 20 s (3) |
| `Live` | 2 | 3 | 1 to 3 | 927,108 | 32 | 53 s (2) |
| `Lost` | 2 | 3 | 1 to 3 | 2,277,062 | 33 | 35 s (2) |
| `Outage` | 2 | 3 | 1 to 3 | 3,253,932 | 34 | 90 s (1) |

The times are those of the model before `Hold`, which made a fifth to two fifths
more states. `mutants.sh`: 19 mutants, 25 s on 8 cores before the last three.

## What holds, within those bounds

- `NoLoss`: the job is in the queue, in `failed_jobs`, or done.
- `Settled`: when nobody is at work on it, a record is that of a job that
  failed for good. The exceptions are below.
- `OwnerDeletes`, `OwnerReleases`, `OwnerExtends`, `OwnReport`: no worker, and
  no master for it (`Reclaim`, and `Hold` while it decides whether a job it
  timed out fails), touches a reservation that is not its own, also after the
  job was retried with the same id and has as many attempts again.
- `SingleWinner`: one worker removes a job, once for each time it was queued.
- `SingleFailure`, `NoFalseFailure`: `JobFailed` comes once, and not for a job
  that was done.
- `FailedIsOver`: `JobFailed` is of a job that has left the queue.
- `Guarded`: no script acts on a job with other attempts than the caller's.
- `Ends` (`Live`): with workers that go on, every job ends.

`Mixed` leaves out what the worker of 1.32 does wrong itself, which it goes on
doing until it is replaced: it deletes the earlier record before it writes the
new one, ignores a refused removal, and knows a reservation by its attempts.
The retry is always one of this version.

## When the reply to a removal is lost

The script ran, was refused, or never ran: the worker cannot tell. It asks
once more (`"again"`), and if that is refused too, whose the job is (`"ask"`).
`NoLoss`, `Settled`, `SingleWinner`, the four of the owner and `Guarded` hold
in `Lost` and in `Outage`, so nothing is lost and no worker
touches a job that is not its own. What is told of it does not always hold:

| Promise | `Lost`, before 1.34 | `Lost` | `Outage` |
| --- | --- | --- | --- |
| `FailedIsOver` | 5 steps | holds | 6 steps |
| `NoFalseFailure` | 8 | 10 | 9 |
| `SingleFailure` | 14 | 16 | 15 |
| `FailureIsTold`: who removed a failed job tells it | holds | 10 | 10 |

- Before 1.34 one lost reply was enough: the failure was told and its record
  stayed, whoever had the job. The mutant `lost` is that worker.
- `NoFalseFailure`, `SingleFailure` in `Lost`: another worker takes the job and
  ends it before the first one has asked again. That one finds it gone, which
  is also what its own removal leaves. Taking the record back would lose the
  job in that case (the mutant `gone`), so the record stays and the failure is
  told: of a job that is done, or a second time.
- `FailureIsTold`: the removal ran, `queue:retry` queues the job, and a worker
  has it before the first one asks. That one takes it for a job it had lost,
  and tells nobody. Whoever retried it had seen its record.
- `Outage`: the job can be in the queue still. A retry is refused
  (`JobStillQueuedException`) until a worker has ended the job. If that one did
  it, the record is there still, and the next retry runs it again.
- `Settled` leaves out the records in `"doubt"`, whose writer never learned
  what became of the job.
- A job that is done, whose removal has no reply, is not asked about again:
  nobody sends `JobProcessed`, and the job runs again if it is there still.

`queue_lost_removal_test.dart` plays the schedules of that table on a real
Redis.
What a listener of `JobFailed` has to stand is in the guide.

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
  writer dies before it can take it back; and on the last try, when whoever has
  the job can only fail it. That worker may have failed it already, and a retry
  have run it with success, before the held-up writer writes: then the record
  is of a job that is done, and the next retry runs it again.
- Beside workers of 1.32, a record that is taken back can be the one such a
  worker counts on, and the job is lost. It takes a worker that is held up in
  that one `DELETE` while the job is reserved twice more, or a worker of 1.32
  that allows fewer tries (`--tries`) than the one that takes back. Neither can
  happen once all workers are of this version.
- `queue:retry` of 1.32 pushes a job also while a worker has it. The attempts
  start at 0 again and `reservation` stays, so after a pop by a worker of 1.32
  the job looks like the first worker's reservation, which removes it: lost. Not
  in the model; `queue:retry` of this version refuses such a job.

## Are real runs in it?

`QueueTrace.tla` puts a recorded run of the real queue beside the model: is
there an order of the model's steps that does what was recorded, with the same
arguments and the same answers? `test/queue_traces_test.dart` records the runs
and asks TLC. It needs a Redis in `DARAVEL_TEST_REDIS`, Java, and the
`tla2tools.jar` of `TLA2TOOLS` or the one that `check.sh` has loaded; without
one of them it is skipped and says which. `models.yml` runs it beside the
configurations, also for a pull request that changes the test.

```sh
DARAVEL_TEST_REDIS=redis://127.0.0.1:6379/15 TLA2TOOLS=/path/tla2tools.jar \
  dart test test/queue_traces_test.dart
```

Thirteen short stories, on lists and on streams: two workers in isolates of
their own, `queue:retry`, the master's hand-back, `failed_jobs` in a SQLite file.
Nothing in `lib/` knows of it. Each process reaches Redis through a proxy of
the test, which wraps every script of the driver in one that appends its result
to a list, in the same step; the steps on `failed_jobs` are appended by a
database driver around the real one, and the story holds the other processes
where their order matters. A script the proxy does not know, a call without a
record or a statement it cannot place is an error of the recording, never a
fit.

The same test takes a guard out of a script on its way to Redis and wants the
run refused at that script: the identity of the reservation in `touch`,
`release`, `delete`, `reclaim` and `state`, the job that is gone in `state`,
and both answers of `push`. Not found by any story:

- the attempts beside the identity, in all five: they differ only beside a
  worker of 1.32, which is in `Mixed` and in `queue_reservation_test.dart`;
- a `touch`, `release` or `reclaim` by the owner of a job that waits again.
  With one job and one report of a death nobody gets there.
  `queue_beyond_model_test.dart` does, with a second job and with a hand-back
  that names no reservation.

A run that fits is one that the model has. It does not say that every run of
the queue is, nor that the model is right, nor anything about time.

## What it does not say

- Nothing about a job queue with its `failed_jobs` in the same database: there
  one transaction holds both.
- Nothing about a retry without a transaction (a failed job provider of an
  application, or the `sync` queue): it pushes, then deletes the record by its
  id. Such a provider may replace a record in two steps; with workers of this
  version only, TLC found nothing broken by that either (the mutant `step` run
  with `Control`: 811,431 distinct states).
- Nothing about several jobs, their order, batches, chains, unique locks,
  `retryUntil`, `queue:clear`, or a quarantine by the Horizon master, which
  goes the way of a failing worker.
- A script is one step. How the list and the stream engine do that step is for
  the tests (`queue_races_test.dart`, `queue_reservation_test.dart`), which
  play the traces against a real Redis, and for `queue_traces_test.dart`.
- Redis keeps what it has acknowledged. A failover that loses writes, or an
  evicted key, is not in the model.
- An identity (`reservation`) is taken to be unique. It is a random number of
  the isolate and a counter.
- `FailureRecord.write` gives up after three rounds; the model goes on.
