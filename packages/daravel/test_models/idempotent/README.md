# One Idempotency-Key, one run

Requests with the same `Idempotency-Key`, each at a node of its own, all with
one store for the lock and the record (`IdempotentMiddleware`): the look, the
lock, the look under it, the handler, the record, and the lock that is let go.
The question is whether the handler runs once, who gets which answer, and
whether a key may stay taken, whatever fails, comes late, stands still or dies
between any two steps.

It is a drawing of the code, made by hand. What TLC says holds for the drawing,
within the bounds below. `stamps.txt` names the code of each step: when that
changes, compare the two, change the model if need be, run `./check.sh`, and
then `dart run tool/models.dart --stamp=idempotent`.

## Running it

```sh
./check.sh                 # every configuration
./check.sh Fails           # one
./check.sh Fails Once      # one property of it, with a shortest trace if broken
./mutants.sh               # each of 21 mistakes must be found
./witnesses.sh             # the interesting ends can be reached
```

Java 11 or later. `TLA2TOOLS` or `TLA2TOOLS_JAR` names a `tla2tools.jar` you
have; without it `check.sh` loads release v1.7.4 once into the user's cache.
`TLC_WORKERS` (2), `TLC_HEAP` (1g), `TLC_TIMEOUT` (175s) and `TLC_FP` (27: with
which of its 131 functions TLC makes a fingerprint of a state) can be set. On two
cores of a laptop `check.sh` took a minute and a half, `mutants.sh` two minutes and
`witnesses.sh` almost three.

| Configuration | Distinct states | Bounds |
| --- | ---: | --- |
| `Fails` | 137,234 | two requests; two things go wrong, of all below but the last two |
| `Others` | 22,136 | three requests, some with another body or of another user; nothing goes wrong |
| `Clocks` | 6,808 | two requests; the clocks of some nodes are far ahead; a call fails |
| `Damage` | 22,900 | three requests; two of: a node dies, a record is damaged, its time ends |
| `Live` | 9,946 | two requests; a node dies or the store is away; that things go on |

## Reading the steps

- The state is one record, and what the code does is a function from one to the
  next. A step is one call of the store with what the code does by its answer:
  anything may come between two of them.
- A client that broke off and comes again is the next request. That it has gone
  changes nothing at the server.
- `at` says where a request is: `look` (before the lock), `take`, `again` (the
  look under the lock), `mark` and `third` (at a damaged record), `check` (is the
  lock still mine), `work`, `add`, `see`, `add2`, `see2` and `put` (the record is
  written), `free`, `end`.
- `got` is what its client was told: `own` (the answer of its handler), `kept`
  (that of the record), `later` (a `409` or a `503` with `Retry-After`), `last`
  (the `409` without), `other` (the `422`).
- `did` is what its handler did: `no`, `busy`, `refused` (a 4xx, which leaves the
  key free), `final`, `kept` (and the record is there), `past` (its time is over),
  `spoilt` (and it was damaged before).
- `rec` is the record of a key: `full` or `bare` (an answer that was too large, a
  stream), `bad` (damaged), `old` (damaged and past its time, which a file does
  not tell), `mark` (`_ended`, which takes the place of that).
- Time is no number. A lock ends (`Expire`) only when nobody extends it: the
  holder has let it be, died or stands still, or the store is away. That the
  extension comes in time otherwise, three turns for each `lockFor`, is taken for
  granted; `Beat` is the turn that fails, or whose no comes late. A second late no,
  with no yes of a later turn than the first, ends the extension: a store that
  slow counts as `away`.
- `lost` says why the run of a request is no longer guarded. Without a reason a
  second run breaks `Once`.

What may go wrong, `Mishaps` times in all: a call `fail`s, undone, done, or done
later (`air`); a turn of the extension does (`beat`); the request is `cancel`led
before its handler; the node may `die`, or `stand` still for longer than the lock
lasts; the store goes `away` for longer than that, whole or the values alone; it
`drop`s a lock or a record; a record is `damage`d; its time comes to an `end`. A
handler that takes longer than the extension lasts (`long`) may always come.

## What holds, within those bounds

- `Once`, `Guarded`: the handler of a key runs once, and whoever has run, or is at
  it, is guarded by the lock or by a record, until one of the reasons below.
- `Own`: nobody gets the answer of another user, route or body.
- `Same`: a record is not replaced while its time lasts, also when two have run.
- `Told`: who is told to come back, or gets the answer of another request, has
  not run; who has run gets what its handler said, whatever the store does.
- `Last`: the `409` without `Retry-After` is of a key that was used.
- `Stops`, `Frees`: nothing extends the lock of a request that is over, and each
  lock is let go in the end, so who was told to come back finds an answer or a
  free key. This holds for a handler that never ends too.
- `Moves`: a request ends that does not wait for its handler.

## When the handler runs twice

`witnesses.sh` has a shortest trace for each, and there is no other reason. The
guide names them (`docs/guide/routing.md`, "It is not exactly-once"):

- `NotDied`: the node died after the handler had begun and before the record was
  there.
- `NotStood`: the node stood still for longer than the lock lasts, with the
  handler at work.
- `NotAway`: the store was away for longer than the lock lasts.
- `NotGaveUp`: it was away for longer than the server tries to write the record.
- `NotLong`: the handler took longer than the lock is extended for.
- `NotDropped`: the store dropped the lock or the record before its time.
- `NotClock`: the store goes by the clocks of the nodes (`database`), and that of
  one is ahead by more than what is left of the lock: two thirds of `lockFor` at
  the least, as it is extended after each third.

## What it showed

Four mistakes in the code, which are mutants now, and tests in
`test/http/idempotent_guard_test.dart` and `test/cache/lock_refresh_test.dart`:

- The time for which the lock is extended was counted from its beginning, and
  that for which the answer is tried again from the end of the handler. After a
  slow handler the lock ended while the answer still waited for the store.
- A no to one turn of the extension ended it, also when a later turn had asked
  meanwhile and was told yes, before that no or after it: the stores say no when a
  yes took as long as the lock lasts.
- A handler that ended when the lock was extended no more, and had not run out yet,
  wrote its answer without an extension. The model had not shown it: `long` was a
  reason for the loss at any time there, and is one only while the handler runs now.
- With the `file` store one failure to write the lock file gave back the half of
  the lock that the isolates of the process share. The next turn was a no.

And two reasons for a second run that the guide did not name: `NotStood` and
`NotClock`.

## The same rules on the code

`test/http/random_idempotent_test.dart` has the middleware itself take a store
that does one call at a time, in an order made by chance, and fails: before the
call, after it, or before it does it all the same later. It asks for one run, one
answer and a key that ends up free. It has no time: the ends of locks are the
tests' of `idempotent_guard_test.dart` and `idempotent_hung_test.dart`.

## What it leaves out

A `DB.transaction` around the route: the record waits for its end, the lock may
be part of it, and what became of it may be unknown. The tests for that are
`test/http/idempotent_transaction_test.dart`, `idempotent_unknown_commit_test.dart`
and `test/database/idempotent_database_test.dart`.

How long anything takes, and with it that a turn of the extension comes in time;
how the stores do a call in one step (`test_models/coordinator` has the locks of
the `process` store); which requests are one route and one user, and what a
fingerprint covers; what of an answer is kept; `authorize()` before a repeat gets
it.

A `put` in the place of a mark that is done after its caller has given it up. It
can replace the record of a request that ran meanwhile. A database stops a
statement that is given up, and Redis may do it late; but it takes a damaged
record whose time is over, a store that stops answering then, and another run.
