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
`check.sh` takes half a minute, all of `mutants.sh` (33 mutants) two minutes on
seven cores. `.github/workflows/models.yml` runs both every week, and for a
pull request that changes a file here.

## The slices

| Configuration | Distinct states | Bounds |
| --- | ---: | --- |
| `Recovery` | 354,512 | one connection and the one that takes its place; A, with one write or a transaction of one statement, one savepoint and two attempts; then B, with one write; one cancel at a time |
| `Reads` | 24,377 | three short reads that share one connection, and the next to use it |
| `Kept` | 5,858 | two connections, one statement, two changes of its table, five ticks, of which two are a minute |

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
  of it, is sent again by itself. `FewSends`: four times at most in all.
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
  minute ago or longer.
- `OwnAtOnce`: after an `ALTER` of this pool, and the end of its transaction, no
  statement of it does at all.

## What we do not promise

- `AtOnce` of `Kept`: for up to a minute, after another process has changed the
  table, a kept statement can still go by the old one where the server raises no
  error for it. (`./check.sh Kept AtOnce` has a trace.)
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
  connection, and in doubt.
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
