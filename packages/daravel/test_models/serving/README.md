# The server's line in a storm and in a stop

One worker, from the moment a request is handed over to its end: the line for
the event loop (`LoopLine`), the gate for a handler (`HandlerGate`), the line of
the refusals (`RefusalLine`), and the stop (`ServerEngine._drain`,
`_stopTransport`). The question is whether each request gets exactly one end,
whether a line may stand still, and whether a stop ends, whatever comes between
what.

It is a drawing of the code, made by hand. What TLC says holds for the drawing,
within the bounds below. `stamps.txt` names the code of each step: when that
changes, compare the two, change the model if need be, run `./check.sh`, and
then `dart run tool/models.dart --stamp=serving`.

## Running it

```sh
./check.sh                 # every configuration
./check.sh Line            # one
./check.sh Line Warned     # one property of it, with a shortest trace if broken
./mutants.sh               # each of 24 mistakes must be found
./witnesses.sh             # the interesting ends can be reached
```

Java 11 or later. `TLA2TOOLS` or `TLA2TOOLS_JAR` names a `tla2tools.jar` you
have; without it `check.sh` loads release v1.7.4 once into the user's cache.
`TLC_WORKERS` (2), `TLC_HEAP` (1g), `TLC_TIMEOUT` (175s) and `TLC_FP` (27: with
which of its 131 functions TLC makes a fingerprint of a state) can be set. On two
cores of a busy laptop `check.sh` took 2 minutes and 20 seconds, `mutants.sh` two
minutes, most of that to start Java, and `witnesses.sh` 35 seconds.

| Configuration | Distinct states | Bounds |
| --- | ---: | --- |
| `Line` | 474,985 | three requests, no gate; both engines, `HTTP_MAX_IN_FLIGHT` 2 or none, with and without `HTTP_MAX_QUEUE_DELAY` |
| `Gate` | 322,986 | three requests, one place, `dart:io`, `HTTP_MAX_IN_FLIGHT` 2 or none |
| `Auto` | 237,265 | three requests, a limit that goes from 1 to 2 and back, handlers that step aside, a transport |
| `Live` | 19,142 | two requests, one place, both engines; the first may be a health probe; that things go on |

In the first three one thing may go wrong at any time: a client goes, a request
fails as it is begun or refused, or a refusal cannot be told.

## Reading the steps

- The state is one record, and what the code does is a function from one to the
  next. A step is a run of the event loop, made of these. A turn of `LoopLine` or
  `RefusalLine` takes several requests; here each has a turn of its own, so that
  anything may come between two of them, which is more than can happen.
- `Come` hands a request over. That the loop is behind, or that a handful of its
  batch has come before, is a choice: it may wait in line whenever nobody does,
  and must when somebody does.
- `at` says where a request is: `line`, `gate`, `woken` (a place is its own, and
  it does not know yet), `sent` (away from the gate, likewise), `work`, `aside`,
  `yes` and `no` (an answer or a refusal of one in flight is being written),
  `after` (it is, and `terminate()` runs), `untold` and `told` (a refusal waits,
  or is being written, with nobody in flight), `gone`.
- `end` says what the client has: `none`, `given`, or `cut`, which is also one
  that went by itself.
- Time is `late` (half of what the stop had left is gone, or one refusal is the
  first of all) and `over`. Both may come at any moment, `late` first.
- `Closed` is where the engines differ: a transport is closed once each request
  it handed over has its end; `dart:io` has all told that wait for it, closes, and
  waits for what is being written.

## What holds, within those bounds

- `OneEnd`, `NoneLeft`: one end for each request, never two, and nobody without
  one when the stop has ended.
- `Counts`, `Bounds`, `Taken`: `inFlight` and the places are the numbers of the
  requests that have them, never more than allowed; a place that is free is taken
  by who waits for one.
- `TurnDue`: while somebody is in a line, its turn is planned.
- `Order`: nobody begins before one that came earlier and waits.
- `Shut`: once it is late nobody is let in but a health probe, and after the end
  no handler begins.
- `InTime`: a stop that is not forced cuts off nobody before its time is over,
  and nobody is refused without a reason.
- `Warned`: before the time is over those in line have begun to be refused.
- `Waited`, `AtOnce`, `Emptied`, `Once`: the stop waits only for somebody who is
  there, not at all once it is forced, leaves nobody at the gate, and completes
  once.
- `Stops`, `Moves`: a stop ends whatever the handlers do, and who is in a line of
  the event loop leaves it.

`Warned` was broken for the code: on `dart:io` half of the time counted only if
somebody waited when the last call ended. Who came after that, on a connection
that was open, was served until the time was over, and the others were cut off
without an answer. The test is in `test/http/line_before_handlers_test.dart`.

## The same rules on the code

`test/http/random_stops_test.dart` has the engine itself take loads, failures and
stops at random, 450 of them, on a transport and an event loop of the test's own,
and asks after each turn of that loop what is asked here: one end, `inFlight`, the
places, the order, a stop that ends in its time, at once when nobody is left, and
begins nothing once it is forced. One of its tests has a course that the model
showed and chance did not find: the last in line is refused when nobody is at work
any more. It does not cover `dart:io`, nor half of the time of a stop, which is
measured by a clock that a test cannot hold.

## What it leaves out

How long anything takes, and with it who is refused in a storm and what share the
refusals have (`LoopPatience`, `LineDoor`, `RefusalLine`'s share, how many are
begun in a turn): each refusal for `HTTP_MAX_QUEUE_DELAY` is a choice here. The
tests of a storm are for that (`test/http/transport_storm_test.dart`).

The connections: `dart:io`'s refusals of a request that it has not read, those
that wait in the kernel, bodies, streams, WebSockets (also the 256 handshakes a
stop lets in beyond its limits) and the second for which `dart:io` waits for a
refusal that its client does not take. That a transport keeps to its word: its
`close` ends once all have their answer, and it hands over nobody after that. A
transport whose `forceClose` hangs, a step of the stop that throws, and several
servers in one isolate.

On `dart:io` one refusal for `HTTP_MAX_QUEUE_DELAY` is the first of all only if
somebody waited when the last call ended; otherwise each is still judged for
itself. On a transport it always is. The model has both, as the code does.
