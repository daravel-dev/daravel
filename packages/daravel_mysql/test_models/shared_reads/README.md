# The shared reads of MySQL and MariaDB, as a model

TLA+ slices of `DB_MYSQL_SHARED_READS`: reads of several callers that go out in
one write over one connection of the pool, the `KILL QUERY` for one that holds
the others up, its second run, and the way of the connection back to the pool;
the prepared statements that a connection keeps; and what the server's own limit
on a statement has hit. TLC tries every order of
their steps within the bounds below.

They are a drawing of the code, made by hand. What TLC says holds for the
drawing, within the bounds. Whoever changes one of the functions changes the
slice as well.

`stamps.txt` names the code of each step, with a hash of it. When that code
changes, `dart run tool/models.dart --check` (CI) is red and names the step:
look whether it still does what the code does, change the slice if not, run
`./check.sh`, then `--stamp=shared_reads`. A stamp says that somebody looked,
not that the two agree.

```sh
./check.sh                    # every configuration
./check.sh One                # one
./check.sh One NextUserSafe   # one property of it, with a shortest trace if broken
./mutants.sh                  # each guard is taken out once and must be missed
./mutants.sh Kept             # those of one configuration
```

Java 11 or later is needed. `TLA2TOOLS` names a `tla2tools.jar` you have;
without it `check.sh` loads release v1.7.4 once into the user's cache. Either
way its checksum must be a known one. `TLC_HEAP` (2g), `TLC_TIMEOUT` (900s) and
`TLC_WORKERS` (2) can be set, and `JOBS` (2), how many mutants run at a time.

## The slices

`Shared.tla` has the callers, the connections and the KILL, `Kept.tla` the
statements of one connection, `Limit.tla` its batches one after the other, on a
MariaDB with a limit (`max_statement_time`) that stops a read without an error
at times. W is a transaction or a write that wants a
connection too. "Lost" is how many connections may end, the pool's, one that is
being opened or that of a KILL; "odd" how often the server, or something in
between, gives one answer too many or too few; "error" how many reads the server
refuses; "gone" how many callers are cancelled, or have no time left, which nobody
notices until somebody looks; "asked" how often the driver asks,
behind the last answer of a batch, how many statements the server's own limit has
hit.

| Configuration | Distinct states | Bounds |
| --- | ---: | --- |
| `One` | 2,276,420 | a pool of one; 2 reads and W; lost 2, odd 1, error 1, gone 1, asked 1 |
| `Three` | 6,957,180 | a pool of one; 3 reads and W; odd 1, error 1 |
| `Two` | 3,483,375 | a pool of two; 2 reads and W; lost 1, error 1, gone 1 |
| `Live` | 165,598 | a pool of one; 2 reads and W; lost 1, gone 1; that everything ends |
| `Kept` | 6,006,164 | 3 texts, 2 of them kept, 3 reads in a batch, 6 sends, 6 numbers; 4 ticks, of which 2 are the minute |
| `Limit` | 24,274 | 3 batches of up to 2 reads on one session; the limit is 3 steps of time, and the driver asks from 2 on |

`Three` takes longest: six and a half minutes with four workers, on a laptop that
had other work. With "lost 1" as well it has 15,191,424 states, and holds, too,
in twice the time. `Limit` holds with 3 reads in a batch too (868,291 states).

TLC takes two states for one when both have the same fingerprint. It has 131
functions for that and picks one at random, unless told which. `check.sh` tells it
27, so that a run is the same each time. What that costs: two states that
this one mixes up are mixed up in every run, and what is behind the second is
never seen, while another function would tell them apart. TLC says how likely
that is at the end of each run. `TLC_FP=5 ./check.sh` takes another (0 to 130);
do that now and then.

"Division by zero" at the end of a run that has found nothing was no matter of
that function, though it seemed so. The Java that comes with an IDE of JetBrains
(seen with 25.0.4 on Windows) reads and writes files in a way of its own, and
loses some of what TLC writes to two of them at once. TLC then finds the same
number twice among its fingerprints. `check.sh` switches that off
(`jbr.java.io.use.nio`); another Java does not know the word. `Clear` of the
coordinator failed in four runs of five with function 27 before, and in none of
eleven since. As long as all states fit into memory, as here, the file is written
at the end only, and what TLC had found by then was right.

## What holds, within those bounds

`One`, `Three`, `Two`:

- `OwnRows`: nobody gets the rows of another, also when an answer is missing or
  there is one too many.
- `ToldOnce`: each caller is told one thing, once.
- `NextUserSafe`: a KILL stops nobody but a read of the batch it was for.
- `NoForeignStop`: a read that was stopped for the others is not told so. It
  runs once more.
- `NothingCut`: nor does it get the answer to nothing (no rows, or a count of 0)
  with which a MariaDB now and then ends a read that it stops, without an error.
  In `One`, `Three` and `Live` the server does that at any time; in `Two` it
  gives an error each time, as a MySQL does, and rows are believed there.
- `NoStaleSend`: nothing is sent for a caller that is gone, or was told
  something already.
- `BackOnce`, `NothingUnread`: a connection goes back to the pool once, with
  nothing unread on it; so it does to the next that runs once more. (A second
  time is seen where nobody waits for it: whoever waits has it at once, and
  then it looks like theirs.)
- `EndsOnce`: a batch ends once, also when its time is up while the driver asks
  what the server's own limit has hit.
- `AtMost`: no more connections of the pool are open, or being opened, than
  allowed. That of a KILL is not one of the pool, and comes on top.

`Live`, when the client's own steps and timers come sooner or later, though the
server may say nothing any more:

- `Heard`: each caller that waits is told something.
- `ComesBack`: each connection that is lent comes back.

`Kept`:

- `NotClosed`, `OwnNumber`: nothing runs under a number that was closed, or that
  the server has given to another statement since, one of the same text included.
- `WithinAMinute`: no statement runs that was a minute old when it, or the batch
  it is in, was begun.
- `Few`, `Once`: no more are kept than allowed, and each text once. (A
  text is here the SQL with the types of its values, by which one is kept.)
- `NoneLeft`: the server holds none that the client neither keeps nor is about to
  close.

`Limit`:

- `LimitTold`: nobody gets the answer to nothing of a read that the limit has cut
  short, also when several answers are read at once, when nobody answers the
  question how many it has hit, when it hits that question, or when the driver
  did not know the count before.
- `NotAgain`: as long as the driver knows the count, no read runs once more
  because of it unless the limit has hit one of its batch without an error.
- `NeverMore`: the driver never believes in more hits than there were.

`LimitTold` holds as long as nobody sets the count back (`FLUSH STATUS`) between
two batches: with that, as many hits as before look like none (mutant `flush`;
the comment in `_LimitCheck._end` says so).

`mutants.sh` breaks each of them at least once.

## What it has found

`NextUserSafe` was broken: a KILL was sent, and its own connection ended before
the answer. `_killRunningQuery` gave false, as for a KILL that was never sent,
`_stop` did not look, and the connection went to the next caller, whose statement
that KILL could stop. Now such a connection is closed (`_Kill.unknown`;
`KillLost`, mutant `lost`; `shared_reads_test.dart`, "whose KILL was sent before
its own connection ended"). One whose KILL was never sent is kept, as before.

That a MariaDB stops a read without an error was measured, not found here: the
server of this model gave an error each time. Now it may do both, and the rule
of before, by which only an error made a read run once more, breaks `NothingCut`
(mutant `cut`; `shared_reads_test.dart`, "whose KILL ends … with the answer to
nothing").

That a look can end the wait of the caller it looks at was not found here either,
but by a random test on a real server, before the release of 1.36.0. Work whose
time is up is cancelled by whoever looks at it first, and that can be the driver
while it puts a batch together for others: the wait of that caller ended there,
the driver ended it once more behind the look, which threw, and the batch was
never sent. The model had a caller go only between two steps of the driver. Now
`Notices` is that look, inside of `Use`, and a driver that ends the wait again
breaks `ToldOnce` after 6 steps (mutant `joins`; `shared_reads_test.dart`, "one
whose time is up when its turn comes"; `time_storm_test.dart` looks for others of
the kind). It is in `One`, `Two` and `Live`; in `Three` nobody goes.

That a batch could end twice was found by a reader, not here, and in no version
of the driver but one without the rule that prevents it: no test missed that
rule. When nobody waits for a batch any more, its connection has five seconds,
and is closed then. If the driver has just asked what the server's limit has hit,
that question has a time of its own (`TimeLimit.settling`); without that rule the
batch fails with the question open, and the question ends it once more. The model
let the batch end there as well, and took no notice. Now `Grace` waits for the
question, and without that `EndsOnce` is broken (mutant `settling`;
`shared_reads_test.dart`, "a batch that nobody waits for any more ends once").

Something else came up when the model was compared with the code once more, in
what it leaves out: the pool asked a connection that had rested for a minute
`SELECT 1` without a limit, and one whose server says nothing any more kept its
place in the pool. Now it has the limit that the same question has after an error
(`rested_connection_hangs_test.dart`).

## Which code a step stands for

By line as of 1.35.0, those of later without; `stamps.txt` has them by name. *driver* is
`lib/src/mysql_driver.dart`; *connection*, *pool* are files of
`lib/src/wire/src/mysql_client/`.

| Step of `Shared` | Code |
| --- | --- |
| `Ask` | driver 1778 `_withConnection`, 1822 `_onReady`, 1920 `_onNext`; pool 354 `takeReady` |
| `Open`, `Live` | pool 383 `_getFreeConnection`, 718 `_mayOpen`, 756 `_wakeNextWaiter` |
| `Opened`, `OpenFails` | pool 433 `_createAndTrackConnection`; driver 2455 `_whenFree` |
| `WaitOver` | driver 2561 `_watchWaits` |
| `Notices`, `Joins` | driver `_SharedRead.goInto`, `_goTogether`, `_whenFree` (`wait.cancelled`, `joins`); `CancellationToken.throwIfCancelled` of daravel |
| `Use`, `Together`, `Alone` | driver 2188 `_goTogether`, 2960 `_SharedRead.goInto`; connection 4462 `ReadBatch.send` |
| `Read`, `Result` | connection 4575 `ReadBatch.packet`, 4606 `_answered`; driver 2374 `_finish`, 2902 `_SentReads.undone` |
| `Ended`, `Over`, `AfterKill` | connection 4660 `ReadBatch._end`, 4688 `_finish`; driver 2246 `ended` in `_goTogether` |
| `AskLate` | connection 4303 `_LimitCheck.fail`, 4677 `ReadBatch._settle` |
| `Fail` | connection 4701 `ReadBatch.fail`, 3165 `_forceClose` |
| `HandOn` | driver 2038 `_handOn` |
| `Back` | pool 559 `_releaseConnection`, 585 `_returnConnection`, 696 `_retireConnection` |
| `Look` | driver 2322 `_lookAtSent` |
| `KillSent`, `StaleSent`, `KillRefused`, `KillSeen`, `KillLost` | connection 2688 `_killRunningQuery`, 4505 `ReadBatch.stop`; driver 1059 `_mayKill` |
| `KillLate`, `Stopped` | driver 2358 `_stop` |
| `Late` | connection 4537 `ReadBatch._tellLate`; driver 2237 `onLate`, 2983 `_SharedRead.next` |
| `LateAlone` | connection 2566 `_stopCommand` |
| `Grace` | connection 4565 `ReadBatch._tooLate`, `_timeLimit` (`settling`); `TimeLimit._rang` in `time_limit.dart` |
| `Lost` | connection 3165 `_forceClose` |

`Serve`, `Odd`, `KillRuns` and `StaleRuns` are the server's, `Gone` the
application's.

| Step of `Limit` | Code |
| --- | --- |
| `Send`, `Read` | connection `ReadBatch.send`, `_answered`, `_mayBeHit` |
| `End`, `Settle` | connection `ReadBatch._end`, `_settle` |
| `Counted`, `Lost` | connection `_LimitCheck._end`, `fail` |

| Step of `Kept` | Code |
| --- | --- |
| `One` | connection 2355 `_getOrCreateAutoPreparedStmt`, 2385 `_knownStmt`, 3729 `_isOld` |
| `Prepared` | connection 2355 `_getOrCreateAutoPreparedStmt` |
| `Refused` | connection 2750 `_prepareMakingRoom` |
| `Begin`, `Add` | connection 1442 `readTogether`, 4445 `ReadBatch.add` |
| `Go` | connection 4462 `ReadBatch.send`, 1489 `_send` |
| `Alter` | connection 2470 `_invalidateAutoPreparedStmts` |

## What it takes for granted

- A KILL that comes while the session waits for a command, or has only the PING
  to answer, stops nothing.
- When the server has answered the KILL, it has done it.
- A KILL stops one read at most, and a read gets the error of a stopped one from
  nothing else. (1034, which a MariaDB gives at times for it, is also that of a
  damaged table.)
- The number of a session is not given again while a KILL for it is on its way.
- The answers come in the order of the questions, and nothing in between makes up
  an OK. Two answers with the same columns that change places are not noticed,
  nor is an OK that comes before that of the PING.
- What comes behind the answer to the PING comes with it. An answer too many
  that comes after that, when the next statement is out, is taken for its answer.
- In `Limit`: what the limit cuts short without an error has found nothing (no
  rows, or a count of 0), or else is whole. It hits nothing that took less, the
  error 1969 is one hit, and the two clocks differ by less than a tenth.
- `DB_QUERY_TIMEOUT` is set. Without it nobody is told that a server says nothing
  any more, and neither `Heard` nor `ComesBack` holds.
- What the client does between two events is one step, as Dart runs it to its end
  first.

## What it does not say

- Nothing about when a KILL is worth it (`_endSooner`, the budget, how long a
  read has taken before): in the model it may come at any time, once for each
  place in the batch.
- Nothing about which reads may share. Those left behind, as their statement is
  not prepared on that connection, can be any.
- Nothing about the columns of an answer, by which the client can see sooner that
  it is not the right one.
- A read alone, or a transaction, is one statement here, and its own time limit
  one step: its KILL is that of every statement, and older than the shared reads.
- In `Shared`, nothing about the server's own limit: only that a question goes
  out behind the last answer then, and that nobody may answer it (`AskLate`).
  What the count says is in `Limit`, without a KILL, callers who leave or a
  statement alone, whose answer has a rule of its own (`_BufferedReply`).
- Nothing about the `COMMIT` behind a statement on a connection that was not
  opened in autocommit: such a connection never shares its reads.
- Each caller has work of its own. That several belong to the same, and one look
  ends the waits of them all, is not in it, nor what an application does when its
  work is cancelled. `time_storm_test.dart` has both.
- An answer carries the number of its read, so that `OwnRows` can say whose it
  is. The driver has no such number: what it cannot see on the wire is under
  "What it takes for granted". Answers that change places are not drawn.
- A value that cannot be written: `ReadBatch.add` throws then, for its own caller,
  while the batch is put together (`shared_batch_test.dart`).
- A read that finds no company goes out as any other statement (`Alone`). That
  `ReadBatch.send` would take a batch of one is not drawn: the driver has none.
- `Nothing` in `Limit` is one kind of answer. In the code (`_saysNothing`) it is no
  row, or one row whose values are all NULL, 0, an empty text or a text that is
  a zero. A read that was cut short and gives something else, as `COUNT(*) + 1`
  would, is not noticed when the count of hits is not known.
- Nothing about the order in which those run that have to run once more: the one
  that took long is the last of them.
- Nothing about the `SELECT 1` after an error and after a long rest, how old a
  connection may be, the pause after a refusal, or closing the pool.
- In `Kept`, nothing about a statement whose time is up while it is prepared, nor
  about streamed rows. After a lost connection it begins anew.
- No recorded run of the client has been put beside it.
