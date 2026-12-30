# The process coordinator, as a model

TLA+ slices of the coordinator, its workers and the supervisor. Each has
one question, and leaves out what the others are about. TLC tries every order
of their steps within the bounds below; a step is one run of an isolate, and
names the function it stands for.

They are a drawing of the code, made by hand. What TLC says holds for the
drawing, within the bounds. Whoever changes one of the functions changes the
slice as well.

`stamps.txt` names the code of each step, with a hash of it. When that code
changes, `dart run tool/models.dart --check` (CI) is red and names the step:
look whether it still does what the code does, change the slice if not, run
`./check.sh`, then `--stamp=coordinator`. A function that a listed one calls
has a line of its own: a new one needs it too. A stamp says that somebody
looked, not that the two agree. (`test_models/pool` in daravel is of the other
kind: it runs the code itself.)

## Running it

```sh
./check.sh                    # every configuration
./check.sh Window             # one
./check.sh Clear ClearCap     # one property of it, with a shortest trace if broken
./mutants.sh                  # each guard is taken out once and must be missed
./witnesses.sh                # what is not promised can still be reached
```

Java 11 or later is needed. `TLA2TOOLS` names a `tla2tools.jar` you have;
without it `check.sh` loads release v1.7.4 once into the user's cache. Either
way its checksum must be a known one. `TLC_HEAP` (1g) and `TLC_TIMEOUT` (100s)
can be set.
`TLC_FP` (27) says with which of its 131 functions TLC makes a fingerprint of a
state. With a fixed one, two states that it takes for one are one in every run:
give another now and then.
All of `mutants.sh` (29 mutants) takes half a minute on two cores.
`.github/workflows/models.yml` runs `check.sh` and `mutants.sh` every week, and
for a pull request that changes a file here; no test suite does.

## The slices

| Configuration | Distinct states | Bounds |
| --- | ---: | --- |
| `Window` | 27,614 | one key, limit 3, two workers, leases of 1 to 2, a window of 3 ticks, 6 ticks |
| `Clear` | 41,491 | the same with one `clear`, 3 ticks |
| `Direct` | 111 | one attempt, one competitor, a limit of 1, five moments in time |
| `Timing` | 64 | one lease, one refusal or one call |
| `Locks` | 2,264 | one lock, two owners, a call that acquires, refreshes or releases |
| `Order` | 246 | two calls of one worker, every pair of priorities, every change of health |
| `Bulk` | 613 | four bulk calls, a window and a buffer of 2 |
| `Drain` | 11 | up to three bulk calls, normal ones without end |
| `Cleanup` | 965 | the last call of a worker that ends |
| `Ready` | 12 | the last message of an isolate, and its replacement |
| `Stop` | 308 | two workers, one of them respawning, one write put off |

## What holds, within those bounds

- `WindowCap`, `Answer`, `Held`: a limit holds across the end of its window. No
  hit is spent after the end of the window it was leased in, neither from a
  lease that is held nor from an answer that was on its way.
- `OwnRefund`, `Book`: hits go back to the window they are of, and to no other.
- `OwnClear`, `ClearBound`: who clears a key spends nothing of the old count.
  The others spend at most one limit of it between them, until their leases end.
- `NothingLate`, `OneDeadline`, `LateWrite`: once a caller has stopped waiting,
  its call is not begun any more: no hit, no lock, no write to the cache that
  comes over that of the next owner of a lock. Releases, `forget` and the
  flushes are done however late.
- `AcquireStale`, `RefreshStale`, `Compensated`: a yes that took as long as the
  lock lasts is a no, and the lock is given back.
- `FlushFirst`, `CriticalFIFO`, `NormalFIFO`, `BulkFIFO`: `flushLocks` keeps its
  place among the lock calls, and calls of one priority keep theirs.
- `Served`: bulk calls that were put off get their turn though normal ones never
  stop. (While the coordinator is saturated, their turn is a refusal.)
- `PortBound`, `Returned`: however often bulk calls time out, no more of them
  than the window wait on the coordinator's port, and every credit comes back
  when it goes on.
- `Purged`: nothing that a worker registered outlives it, also when it was
  killed before it was ready.
- `Generation`: a message of an isolate that ended is not taken for one of its
  replacement.
- `DoneEmpty`, `NoLateWrite`, `Ends`: `Supervisor.done` comes after the last
  exit, and nothing that was put off is done after it.

## What we do not promise

`witnesses.sh` has a trace for each.

- `Cleared`, `ClearCap`: after `clear` or `flush`, other workers spend what
  they had leased, for `leaseTtl` (200 ms) at most. The guide says so.
- `Degraded`: a limit that fails open lets attempts through uncounted while the
  coordinator does not answer. The guide says so.
- `DirectAnswer`: an attempt counts in the window in which the coordinator took
  it. The answer can arrive in the next one.
- `LostGrant`: a worker that stands still for more than `lateGrantTimeout` (5 s)
  does not give a late lease back. The hits stay counted until the window ends,
  so the limit is lower for that long, never higher.
- `ReuseRelease`, `ReuseRefresh`, `ReuseUndo`: whoever gives the same owner
  string twice has one lock, not two: a late release of the first holder ends
  the lock of the second. `Lock` draws a random owner unless one is given.
- `NormalCritical`, `NormalBulk`, `BulkCritical`, `BulkNormal`: calls of
  different priorities can change places when the caller does not wait for the
  first: a `put` without `await`, then the release of the lock.
- `NoGhost`: the last write of a worker that ended is done within its timeout.
- `Orphan`: a service of an application that is not a `WorkerAwareService`
  keeps what a worker registered. `HealthPeer`: after more than
  `Coordinator.maxPeers` workers, a port learned anew leaves by that bound only.
- `SlowEnd`: an isolate that stands in a native call, or a spawn that hangs, is
  waited for 2 s; then `done` comes without it.

## What it takes for granted

- The Dart VM has one queue per isolate over all its ports, so the exit message
  of an isolate is behind everything it sent. `Ready` and `Cleanup` stand on
  that (their mutants `exit` take it away). Past those 2 s it does not help.
- `Timeline.now` is one monotonic clock for all isolates of the process. The
  system's time is in none of the slices.
- The deadline is looked at and the work begun in one step. A thread that the
  system stops exactly in between can still take a lock late, which its caller
  then releases, or do a late write.

## What it does not say

- Nothing about the services of an application, several keys, several
  spellings of one (their counts have tests), the local copies of the cache
  (`ProcessStore`'s near copies), other stores, or how long anything takes.
- One attempt waits for each answer. In the code several can: each spends one of
  the hits that it brings, as the first does, until the window ends and also
  when the lease is over by then.
- Nothing about more than one process: a limit or a lock of the `process` store
  is one per process.
- The tests play the traces against the real coordinator and real isolates:
  `rate_limit_window_end_test.dart`, `coordinator_late_call_test.dart`,
  `coordinator_bulk_test.dart` and `supervisor_forgets_killed_worker_test.dart`
  in `test/server`.
