# The locks of unique jobs, and of jobs that must not overlap

Two models. `Unique.tla`: the dispatches of one unique id (`Job.uniqueId`), the
lock that each takes, its job on the queue, and how that ends (`QueueManager`,
`JobProcessor`). `Overlap.tla`: jobs with one `WithoutOverlapping` key, the lock
that each try takes, and the handler under it. The question is whether a second
job is queued, or works, while the lock lasts, whether a lock is ever let go by
somebody else or left behind, and whether a job is lost.

They are drawings of the code, made by hand. What TLC says holds for the
drawings, within the bounds below. `stamps.txt` names the code of each step: when
that changes, compare the two, change the model if need be, run `./check.sh`, and
then `dart run tool/models.dart --stamp=job_locks`.

## Running them

```sh
./check.sh                       # every configuration
./check.sh UniqueOne             # one
./check.sh UniqueOne Single      # one property of it, with a shortest trace if broken
./mutants.sh                     # each of 19 mistakes must be found
./witnesses.sh                   # the interesting ends can be reached
```

Java 11 or later. `TLA2TOOLS` or `TLA2TOOLS_JAR` names a `tla2tools.jar` you
have; without it `check.sh` loads release v1.7.4 once into the user's cache.
`TLC_WORKERS` (2), `TLC_HEAP` (1g), `TLC_TIMEOUT` (175s) and `TLC_FP` (27) can be
set. On two cores of a laptop `check.sh` took 80 seconds, `mutants.sh`
two to three minutes and `witnesses.sh` two.

| Configuration | Distinct states | Bounds |
| --- | ---: | --- |
| `UniqueOne` | 37,519 | three dispatches, each in a transaction or not, two workers; one thing goes wrong; the queue and the locks in one database |
| `UniqueTwo` | 117,018 | two dispatches, two workers; two things go wrong; the locks elsewhere |
| `Overlap` | 73,749 | two jobs, two workers, two tries; one thing goes wrong |
| `Live` | 19,572 | the same; a process dies or a handler is late; that things go on |

## Reading the steps

- The state is one record, and what the code does is a function from one to the
  next. A step is one call of a store or a queue with what the code does by its
  answer: anything may come between two of them.
- `Unique`: `at` is where a dispatch is (`open`: it has its lock, and waits for the
  transaction around it; `push`; `queued`; `skipped`; `threw`; `died`), `job` what
  is on the queue of it, and `own` the dispatch that has the lock. `owner` is the
  token in the lock and in the payload; no two dispatches have the same. `left` is a
  lock whose release failed, which is tried again (`_unreleased`).
- `named` says whether the payload names a lock. That of `queue:retry` does not: as
  in Laravel, a job that is tried again after its failure runs beside a later
  dispatch of its id.
- `Overlap`: each try has a number, `run`, the owner of its lock. `beside` are the
  handlers past their timeout, which go on without a worker.
- `why`, `lost` say why a job has no lock any more, or a lock no job. Without a
  reason a second one breaks `Single` or `Alone`.
- Time is no number. A lock may end before its job does (`time`); one that nobody
  gives back ends some day.

What may go wrong, `Mishaps` times in all: a call `fail`s, done or undone; a process
`die`s; a worker `stand`s still for longer than `retry_after`, and another takes its
job; the lock runs out early (`time`); a handler goes on past its timeout (`late`);
somebody `retry`s a failed job. `clear` may always come.

## What holds, within those bounds

- `Single`: while the lock lasts no second job of the id is queued.
- `Locked` (`Unique`): a job that is queued has its lock. No other dispatch, and no
  worker that has lost its job, lets it go.
- `NoneLeft`: a job that ended in any way leaves no lock: done, failed, cleared,
  dispatched in a transaction that rolled back, or pushed in vain. A release that
  fails is tried again.
- `OneHolder`: a worker that lost its job does not end it for the one that has it.
- `Alone`, `Locked` (`Overlap`): two jobs of a key never work at the same time while
  their locks last, whatever the store answers.
- `NotLost`, `Moves`, `Frees`: a job that had to wait is on the queue, or was dropped
  because `dontRelease` says so, or has used up its tries; and it gets its turn.

## What does happen

`witnesses.sh` has a shortest trace for each. A second job of an id is queued when

- `NotTime`: `uniqueFor` ended before the first was done,
- `NotUnheard`: the answer to its push was lost and it is on the queue all the same,
- `NotBetween`: with the locks elsewhere, the worker gave the lock back and stood
  still, or lost the job, before it removed it.

A lock stays until `uniqueFor` ends, a year when the job sets none, when

- `NotDied`: the process that dispatched the job, or cleared it, died before the job
  was on the queue or the lock given back,
- `NotKilled`: the worker of a job died, or could not tell the queue what became of it,
  and `queue:clear` removed the job before another worker took it. The steps have the
  first; for a lock it is the same.

Two jobs of a `WithoutOverlapping` key work at the same time when `expiresAfter` ends
before the first is done (`Overlap`'s `NotTime`). Each try that finds the lock taken
counts: a job may fail without having run once (`NotFailed`).

There is no "unique until processing" in the framework: the lock of a unique job
lasts until it has ended.

## What it showed

One mistake in the code, which is a mutant now, with a test in
`test/queue/unique_lock_release_test.dart`: the next dispatch in a process took over
a lock that a failed push had left there together with its owner. The job of that
push may be on the queue all the same, with only the answer lost, and gave the lock
of the later job back when it ended. And one lock left behind that the guide did not
name: `NotKilled`. Reading the code for the steps showed another mistake, one of time
that the model does not have: a second try to give a lock back waited for its answer
without end, and none came after it. A reader of the code found the next one: a lock
that could not be given back kept those behind it from their try.

## The same rules on the code

`test/queue/random_unique_jobs_test.dart` has the queue manager and the worker
themselves, in two processes, take a queue and a lock store that do one call at a
time, in an order made by chance, and fail before or after it. It asks that a job
that is queued has its lock, that no two have one owner, and that no lock is left
but for the reasons above.

## What it leaves out

A lock without an owner in the payload, of version 1.30 and before: it is given back
by force. A debounced job. Which connection a statement of a database lock is on, and
what a rollback or a savepoint does to it: `test/queue/unique_at_dispatch_test.dart`
and `unique_lock_release_test.dart` have that. The thousand locks at most that are tried again, and the hour for which they
are; that a process which does nothing with the queue does not try. A failed job that
could not be recorded. How a queue reserves a job, and the stores a lock:
`test_models/sql_queue` has the first for a database.
