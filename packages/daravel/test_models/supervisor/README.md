# Stopping a supervisor

Run `bash check.sh`, `bash check.sh Live` and `bash mutants.sh` here.
The scripts use Java and the checked jar in `TLA2TOOLS` or `TLA2TOOLS_JAR`,
or fetch v1.7.4. Four workers, seed 21, 175 seconds per check.
`TLC_FP` (27) says with which of its 131 functions TLC makes a fingerprint of a
state. With a fixed one, two states that it takes for one are one in every run:
give another now and then.
After a change to a declaration in `stamps.txt`, compare the steps below
with the code again and run the checks before renewing the stamps from the
workspace with `dart run tool/models.dart --stamp=supervisor`.
The hashes track token changes. They cannot check that the model is faithful.

One serving slot, one ordinary HTTP request admitted to a handler, one
optional process swap, up to two signals, and `SHUTDOWN_REPORT_FORCED` on or
off. Control and Live each visit 3,158 states (depth 14). These are orders of
steps, with no wall-clock measurement.

## Reading the steps

* Exit follows the death of the original worker. A crash before a stop can
  lead to backoff or exhaust the crash budget with nobody else serving.
  Respawn includes the stop check after the port probe. Started is the
  return of the handle. A paused isolate is killed before it runs and a
  child already launched is asked to drain.
* Swap yields at executable resolution and port checks. Launch is the
  call to startProcess. Registered adds the handle to the incoming bank
  before looking for a stop. GiveUp ends a swap whose child takes longer to
  start than the ready timeout; the child is retired when it comes. Resolve
  rolls back or switches banks, then
  Retire follows the other child's exit. At the switch the new child is told
  that it takes over, for two seconds at most, before the old one is asked to
  drain; a stop meanwhile asks the old one itself, so the model has it asked
  in the step of the switch. The model tracks requests only
  on the original slot, but the proxy lists the ports of both: the other
  child may have had some, before the switch too. The old Launch always
  started the child, even
  after Swap, StopNow. The test in `test/server/process_supervisor_test.dart`
  counts real child starts across that await.
* StopNow cancels timers, requests drain and aborts pending readiness.
  Second covers both another delivered notification and the default
  process exit after the handlers have been cancelled. Accept and Answer
  delimit a request's slot. A request that waits in the event loop's line for
  its turn counts as held from its arrival: it is let in later or refused, and
  the drain waits for the line too. Drained waits for that slot to be released.
  A hung worker need never answer. Cut is a worker that gives its request up
  at the limit of its own drain and says so, a process by the exit code 13, an
  isolate by its census. Exit can instead lose a request to a crash. Finish
  completes early with no workers left to wait for.
* Tick crosses the grace boundary, the shutdown budget plus two seconds,
  then (isolates only) the two-second kill allowance. The parent may
  complete at that limit without confirmation of death.

## Checks and limits

NoLateStart forbids initiating a launch after stop. Kept forbids a normal
drain discarding the request inside grace. ExitCode gives 1 to the fatal
crash loop and to a stop in which a serving worker crashed, and to no other.
A process says by its exit code whether it crashed or a signal ended
it. An isolate says nothing: those that the supervisor killed at the
deadline are no crash. A process that a swap or a restart has just started
does not hear signals yet and ends of the stop's own SIGTERM (-15). It has
served nothing, so it counts as drained; once it hears them it goes on hearing
them until it ends (`StartStop._outliveTerminate`), so that -15 says nothing
else. Told gives 13 only where `SHUTDOWN_REPORT_FORCED` asks
for it and some worker did not end by draining, and there never 0 to such a
stop, nor to one that cost the request. A forced process exit has no Dart
return code.
The mutants remove the wait for the handler and each condition of the
exit codes. Told found a process that a swap had replaced and that crashed
while the server stopped: the code was 0. The tests are in
`test/server/process_supervisor_swap_test.dart`.
Stops requires completion with fair deadline delivery, at most three
deadline steps after stop.

This abstracts prompt signal cancellation, no session cleanup, one
representative crash threshold, ready workers with no shared native
transport and a responsive supervisor event loop. It omits boot failure,
memory stops, Windows, the kernel backlog, socket framing, other processes
on the port, multiple overlapping generations, a release whose
`SHUTDOWN_REPORT_FORCED` is not that of the one before, and timed-out requests
during a successful swap. A crash, a forced exit and a timeout can all
lose work. The checks make no guarantee of an answer then.
