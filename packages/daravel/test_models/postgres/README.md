# The PostgreSQL client, as a model

TLA+ slices of `PgWireConnection` and its pool: what is sent again, what a
cancel can hit, and what a caller is told when no answer came. TLC tries every
order of their steps within the bounds below; a step names the function it
stands for, in the module or in `stamps.txt`.

They are a drawing of the code, made by hand. What TLC says holds for the
drawing, within the bounds. Whoever changes one of the functions changes the
slice as well.

`stamps.txt` names the code of each step, with a hash of it. When that code
changes, `dart run tool/models.dart --check` (CI) is red and names the step:
look whether it still does what the code does, change the slice if not, run
`./check.sh`, then `--stamp=postgres`. A stamp says that somebody looked, not
that the two agree.

## Running it

```sh
./check.sh                    # every configuration
./check.sh Reads              # one
./check.sh Recovery Once      # one property of it, with a shortest trace if broken
./mutants.sh                  # each guard is taken out once and must be missed
./mutants.sh Reads            # those of one configuration
```

Java 11 or later is needed. `TLA2TOOLS` names a `tla2tools.jar` you have;
without it `check.sh` loads release v1.7.4 once into the user's cache. Either
way its checksum must be a known one. `TLC_HEAP` (2g), `TLC_TIMEOUT` (300s) and
`TLC_WORKERS` (2) can be set, and `JOBS` (2), how many mutants run at a time.
`TLC_FP` (27) says with which of its 131 functions TLC makes a fingerprint of a
state. With a fixed one, two states that it takes for one are one in every run:
give another now and then.
`check.sh` takes a minute, all of `mutants.sh` (37 mutants) three minutes on
four cores with `JOBS=4`. `.github/workflows/models.yml` runs both every week, and
for a pull request that changes a file here. The two `*Trace.cfg` need a
recorded run, see [below](#recorded-runs).

## The slices

| Configuration | Distinct states | Bounds |
| --- | ---: | --- |
| `Recovery` | 496,631 | one connection and the one that takes its place; A, with one write or a transaction of one statement, one savepoint and two attempts; then B, with one write; one cancel at a time |
| `Reads` | 24,377 | three short reads that share one connection, and the next to use it |
| `Kept` | 858,923 | two connections, one of them with transactions; two statements on one table, two changes of it, five ticks, of which two are a minute |

In `Recovery` the server may refuse at any point: in front, at the bind, at the
statement, at its own Sync. The network may end at any point, before and after
the server has done what it was asked. The cancel arrives whenever it does.

## What holds, within those bounds

`Recovery`:

- `SuccessSaved`: who is told that it worked has it saved, once.
- `NothingSaved`: who is told anything but success or doubt has nothing saved,
  and nothing of it is saved later. (`NotCancelled` is among the doubts: the
  exception is a plain `QueryException`, and the framework notes the write as
  unknown.)
- `Once`, `RunsOnce`: no write is saved twice, or run twice, though one that was
  refused before it was bound, for its kept statement or for what goes in front
  of it, is sent again by itself. `FewSends`: four times at most in all, also
  when something in between says without end that it has forgotten the front.
- `DoubtSent`: `UnknownWriteException` and `UnknownCommitException` are for what
  was sent, and each for its own kind.
- `CancelIsolation`: a cancel of A does not stop B.
- `CleanLease`: B finds no open transaction, no setting and no unread answer.
- `NoStaleSend`: nothing is sent for a caller whose time is up or who is gone.
- `Drain`, `NoPoisonCommit`: COMMIT waits for the statements before it, and is
  not sent for a transaction that has failed.
- `NothingAlone`: after a body's own COMMIT or ROLLBACK nothing more of it is
  sent, where each statement would be saved alone.
- `Heard`: everybody is told something in the end, also when the server says
  nothing any more.

`Reads`:

- `NextUserSafe`: a cancel of a shared read does not hit who has the connection
  next.
- `OwnRows`: nobody gets the rows of another.
- `NoForeignCancel`: a read that was stopped by the cancel of another is not
  told so; it runs again. `FewRuns`: here three times at most.
- `NoStaleSend`, `Heard`: as above.

`Kept`:

- `WithinAMinute`: no statement goes by a table that somebody else changed a
  minute ago or longer; within a transaction, a minute before its first kept
  statement.
- `OwnAtOnce`: after an `ALTER` of this pool, and the end of its transaction, no
  statement of it does at all.
- `Steady`: a statement that runs again in its transaction goes by the same
  table as before, also when the minute ends in between, unless this pool
  changes the table.

## Recorded runs

`RecoveryTrace.tla` and `ReadsTrace.tla` put a recorded run of the client beside
the model: is there an order of the model's steps that writes, reads and tells
the same, in the same order? What the server does in between is not seen; TLC
has to find something that fits.

`test/database/postgres_traces_test.dart` plays 37 stories with the real client
and PostgreSQL. The recorder is a `RawSocket` that the test gives the client with
`ClientSockets.use`: it writes down each statement as it is written, each word
of the server as it is read, each cancel, each end, and what the callers are
told. `lib` has nothing of it. Between the client and the server is a proxy that
loses a request or an answer, and holds a cancel back or lets it go on late.

```sh
cd packages/daravel
DARAVEL_TEST_PG=postgres://postgres:secret@127.0.0.1:5432/postgres \
TLA2TOOLS=/path/to/tla2tools.jar \
  dart test test/database/postgres_traces_test.dart
```

It is skipped where PostgreSQL, Java or the jar is missing. The user has to be a
superuser: the test makes a role and a database of its own.

A comparison that accepts everything would say nothing, so the test also takes
guards away, and the model has to refuse the run at the step that it names:

- in the proxy: the cancel's connection ends before the cancel is handed on (of
  a write, and of a shared read), a write reaches the server twice, a tag says
  `COMMIT` for `ROLLBACK`, an error is left out;
- in the recorder, which shows the client something else than the server said and
  writes down what it said (`Blind`): the client then does what it would do
  without its guards `tag`, `poison`, `uncertain`, `detach`, `bound`, `channel`.
  The code of the client is not changed for it;
- by hand: eleven histories that the client cannot be made to do.

What the runs have corrected in the model so far: a session that has refused the
front of a write gets none with the next one; a statement is not kept from its
first run on; the server can have forgotten it, and says so before it runs; a
connection is not used again after a cancel was sent and something else came
than the stop, also when the cancel's connection has ended; a front that was
prepared again can be forgotten again, and is then left out.

A run that fits is one run. It says nothing about the others, nor that the model
allows only what the client does: where the recorder sees nothing (when time was
up, when the pool took the connection back), the model may do more. And a run
shows the way that it took, not another to the same step: that a write which was not
sent again was told as a refusal where a connection was free at once, and as an
outage where one was waited for, no story had played. Now two do. `RELEASE` of
a savepoint is not recorded, and `Kept` has no recorded runs: for it there are
`postgres_client_edges_test.dart`, `postgres_kept_types_test.dart` and
`kept_twins.dart`.

## What we do not promise

- `AtOnce` of `Kept`: for up to a minute, after another process has changed the
  table, a kept statement can still go by the old one where the server raises no
  error for it. (`./check.sh Kept AtOnce` has a trace.) In a transaction it may
  do so until the end of it.
- `OneTable` of `Kept`: two statements of one transaction can go by two tables,
  when another process puts one in front of the other and the second statement
  first runs after that. (`./check.sh Kept OneTable`.)
- That a doubt is ever settled. A write told as unknown may be there or not, and
  may come to be there after its caller was told.
- That a transaction whose body ended it itself is judged by anything but the
  tag. `COMMIT` answered with `ROLLBACK` saved nothing, and the caller is told
  that it "ended".
- Anything of a read that is retried after an outage, or of a write that runs
  again because the application asked for it: `attempts` of `DB.transaction`
  runs the whole body again after 40P01 and 40001, and what the body did outside
  the database it does twice.

## What it takes for granted

- The end of the cancel's own connection says that the server has passed the
  cancel on. A proxy that closes it earlier, or answers for the server, takes
  that away, and with it `CancelIsolation` and `NextUserSafe` (mutant
  `channel`).
- A session that waits for a command ignores a cancel. PostgreSQL does.
- What the server says is what it did. A tag that somebody in between makes up
  is believed.
- 57P01 without a tag before it means that a single write is not saved. PgBouncer
  uses the same code for other things; what it says is told as an ended
  connection, and in doubt. So is its 08P01 for a server that it has lost, which
  it is known by: PostgreSQL names a routine with it (`isPoolerInDoubt`).
- Everybody's clock is the client's. In `Kept` two ticks are the minute.

## What it does not say

- Nothing about the protocol below the messages: split packets, sizes, types,
  the login, TLS. The tests of `test/database` do.
- Nothing about `LISTEN`, scripts of several statements, `COPY`, cursors, two
  statements of one body at the same time, or nested transactions deeper than
  one savepoint.
- Nothing about how many connections there are, who gets one first
  (`test_models/pool`), or how long anything takes.
- Nothing about `package:postgres` (`DB_PGSQL_CLIENT=package`), whose
  connections are another client.
- One guard cannot be missed here, and has no mutant: `DB.transaction` looks
  whether its own COMMIT was answered with `ROLLBACK`. In the model, as in the
  code, it sends none for a transaction that has failed.
- `isSpent`, the limit on how many reads are cancelled for others, is a matter
  of cost and not in `Reads`.
- A server or pooler that says it is ready, and nothing of what became of the
  statement, is not drawn. The client closes the connection then and calls the
  statement one that may have run: for the caller the same as an answer lost
  with the connection, which is drawn.
