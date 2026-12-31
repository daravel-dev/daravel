# Two schedulers stopping between lock replies

Run `bash check.sh`, `bash check.sh Live` and `bash mutants.sh` here.
The scripts use Java and the checked jar in `TLA2TOOLS` or `TLA2TOOLS_JAR`,
or fetch v1.7.4. Four workers, seed 21, 175 seconds per check.
`TLC_FP` (27) says with which of its 131 functions TLC makes a fingerprint of a
state. With a fixed one, two states that it takes for one are one in every run:
give another now and then.
After a change to a declaration in `stamps.txt`, compare the steps below
with the code again and run the checks before renewing the stamps from the
workspace with `dart run tool/models.dart --stamp=scheduler`.
The hashes track token changes. They cannot check that the model is faithful.

## What is in the model

Control and Live each visit 10,262 states (depth 16). Two servers each
try one named minute task with both locks. Both pass their filters. Their
UTC start times are seconds 55 and 57, or 59 and 61, so the keys can be
the same or adjacent. Each database operation sees a common clock or
the second server's clock two seconds ahead. The store begins empty or
with a previous overlap lock left by a dead process.

* Claim uses the run's captured minute for onOneServer. A loser never
  asks for the overlap lock. Overlap uses one task key, a distinct owner
  per attempt and a two-second lease. Acquire represents the decisive
  insert or conditional update with a prompt query and a possibly slow
  reply. There are no competing retries by the same owner.
* Stop sets the stop flag while a reply is outstanding. Refused follows a
  busy answer. Start follows a successful one. Release checks ownership
  in both cancellation and normal completion. GiveBack returns just the
  minute claimed here, of every attempt that starts nothing. Die leaves all
  durable state in place.
* Tick advances by seconds through second 3, then past all possible
  expirations after the last acquire. The minute lock ends 23 hours after its
  minute.
  An expired row need not have been pruned to be available.

## Checks

Returned requires every attempt that skipped the task to have returned
its claim. Before the first fix Claim, Overlap (busy), Stop, Refused
left the minute taken; before the second Claim, Overlap (busy), Refused
did. The test in `test/schedule/schedule_sub_minute_edges_test.dart`
uses a database query listener to stop the first scheduler, releases
the earlier lock and tries the same minute on a second scheduler; the one
without a stop is in `test/schedule/schedule_silent_store_test.dart`.

OneServer checks that every execution has its own minute claim.
NoStoppedStart forbids starting after the stop. OwnerOnly checks for
taking an unexpired lease by the acquirer's clock and for releasing
somebody else's. One mutant removes the owner comparison on release, the
other keeps the minute of an attempt that was refused and not stopped.
With fair work and time, Settles requires every attempt to finish or die,
and AvailableAgain requires the clock to pass even the latest expiry.

This does not require a dead scheduler to return its minute, guarantee
execution after both servers skip, or keep handlers apart past lease
expiry. A fast clock can see expiry early. Sub-minute repeats, an
attempt that comes after the 23 hours (it claims nothing), delayed SQL
statements, store errors and stores that do not answer in time, the notes by
which a new scheduler sees what the old one has begun, and abandonment at the
end of a drain are outside these bounds.
