# Stopping a supervisor

Run `bash check.sh`, `bash check.sh Live` and `bash mutants.sh` here.
The scripts use Java and the checked jar in `TLA2TOOLS` or `TLA2TOOLS_JAR`,
or fetch v1.7.4. Four workers, seed 21, 175 seconds per check.
After a change to a declaration in `stamps.txt`, compare the steps below
with the code again and run the checks before renewing the stamps from the
workspace with `dart run tool/models.dart --stamp=supervisor`.
The hashes track token changes. They cannot check that the model is faithful.

One serving slot, one ordinary HTTP request admitted to a handler, one
optional process swap and up to two signals. Control and Live each visit
998 states (depth 14). These are orders of steps, with no wall-clock
measurement.

## Reading the steps

* Exit follows the death of the original worker. A crash before a stop can
  lead to backoff or exhaust the crash budget with nobody else serving.
  Respawn includes the stop check after the port probe. Started is the
  return of the handle. A paused isolate is killed before it runs and a
  child already launched is asked to drain.
* Swap yields at executable resolution and port checks. Launch is the
  call to startProcess. Registered adds the handle to the incoming bank
  before looking for a stop. Resolve rolls back or switches banks, then
  Retire follows the other child's exit. The model tracks requests only
  on the original slot. The old Launch always started the child, even
  after Swap, StopNow. The test in `test/server/process_supervisor_test.dart`
  counts real child starts across that await.
* StopNow cancels timers, requests drain and aborts pending readiness.
  Second covers both another delivered notification and the default
  process exit after the handlers have been cancelled. Accept and Answer
  delimit a request's slot. Drained waits for that slot to be released.
  A hung worker need never answer. Exit can instead lose a request to
  a crash. Finish completes early with no workers left to wait for.
* Tick crosses the grace boundary, the shutdown budget plus two seconds,
  then (isolates only) the two-second kill allowance. The parent may
  complete at that limit without confirmation of death.

## Checks and limits

NoLateStart forbids initiating a launch after stop. Kept forbids a normal
drain discarding the request inside grace. ExitCode gives 1 to the fatal
crash loop and to a stop in which a serving worker crashed, 0 to any other
stop. A process says by its exit code whether it crashed or a signal ended
it. An isolate says nothing: those that the supervisor killed at the
deadline are no crash. A forced process exit has no Dart return code.
The mutants remove the wait for the handler and each condition of the
exit code.
Stops requires completion with fair deadline delivery, at most three
deadline steps after stop.

This abstracts prompt signal cancellation, no session cleanup, one
representative crash threshold, ready workers with no shared native
transport and a responsive supervisor event loop. It omits boot failure,
memory stops, Windows, the kernel backlog, socket framing, other processes
on the port, multiple overlapping generations and timed-out requests
during a successful swap. A crash, a forced exit and a timeout can all
lose work. The checks make no guarantee of an answer then.
