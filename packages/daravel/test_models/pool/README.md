# A model of the PostgreSQL pool

Runs `lib/src/database/postgres/pg_pool.dart` through every order of events, for a few callers and connections. It is for those who work on the pool. It does not make the pool "verified": it says something about the scenes in `play.dart`, and nothing about the rest.

It runs the code itself, so a change of the pool is in the model at once. The other models (`coordinator` and `broadcasting` here, `queue` in daravel_redis) are drawings in TLA+, made by hand: they have a `stamps.txt`, which says when the code they were drawn from has changed.

`make.dart` copies the pool and `pg_alarm.dart` as they are. It replaces only the imports, by the simulated connection and clock of `sim.dart`, and the milliseconds by which a timer is rounded. `play.dart` has callers that use the pool as `postgres_driver.dart` does. A connect may also end with the server having no connection left; that the pause after it is over is an event, too, and that the pool then asks again for those that wait (twice at most in one order). Whatever takes time (a connect, a reset, a statement, an answer, the closing of a socket, the next deadline, `close()`) is an event, and `main.dart` tries each that can come next, from the start each time. In five scenes a caller also comes or leaves, or the pool closes, after any microtask of another event.

After each event:

- no connection has two owners, or an owner while reads share it, and nobody gets one that is closed or as another left it;
- the pool counts as many places as it has connections, and not more than it may;
- nobody waits while a connection or a place is free, and a read not while there is room for it;
- of the lines that reads share, as many are kept as callers wait for a connection of their own, and none when nobody waits; and as many of those that move, after somebody came to wait, a line began or a read left others behind;
- no place is promised to nobody;
- who gave up (its token was cancelled) waits no more, stands in no queue, and gets nothing.

And from there, once with everything ending well and once with nothing answering until every deadline is over:

- nobody waits any more once every deadline is over, and nobody fails when all goes well;
- `close()` ends, with force also while callers are at work and after a first close without it, and leaves no connection, no place and no timer.

```sh
cd packages/daravel
dart run test_models/pool/make.dart lib/src/database/postgres test_models/pool /tmp/pool
dart compile exe --enable-asserts /tmp/pool/main.dart -o /tmp/pool/model
/tmp/pool/model all        # every scene to its end: less than a minute
/tmp/pool/model compare    # see below: about 5 minutes
```

`test/database/postgres_pool_model_test.dart` runs it to 7 events, and with each fault of `make.dart` put into the pool: the model has to find every one. Two of them the pool really had.

States that look the same are tried once, so a look that leaves something out would hide orders. `compare` takes every order that leads to a known look and compares the looks of all that can follow at the next event. The first version of the model did merge states that differ. With this one the first 13 scenes ran to the end, 353,093 pairs, and none differed; of `full`, `full-closing` and `shared-full`, which came later with what the server refuses, the first 20,000 pairs each. Run it again after a change of `look()`, of `sim.dart` or of a scene.

What that does not prove:

- It compares looks with looks. Something that `look()` leaves out, and that shows in no look afterwards either, is not found. Nor are two looks with the same 64-bit hash.
- That two states look the same says nothing of the run-outs from the second: only the first of them is run out.
- It holds for these scenes, and for the pool as it is, not for one that is changed.

Not in it:

- The connection itself. What a cancel, a reset or a lost server does in `pg_connection.dart` is written down again in `sim.dart`, and how the driver uses the pool in `play.dart`: a change there has to be made here by hand.
- A slow read that is stopped for those behind it: nobody asks whether there is room elsewhere (`_hasRoom`).
- A read that is sent again on a connection of its own, and one whose time is over while it waits for a line.
- The age and the use of a connection as reasons to replace it.
- More than two connections, and so many callers as a real pool has.
- That a look ends what it looks at. `CancellationToken.throwIfCancelled()` cancels work whose time is up, and the shared reads of the MySQL driver once ended the wait of another caller by it in the middle of a step. No step of this pool looks at the work of another caller: the one look, at the start of `_whileWanted` in `pg_pool.dart`, is at the work of whoever asks, before anything is done for it. The connection does look at the reads of others, in `_sendReads` of `pg_connection.dart`; `test/database/postgres_time_storm_test.dart` runs that, with work whose time runs out. Here a caller leaves only as an event, each with a token of its own.
- What somebody is told who has waited too long (`_whyNone`): it changes nothing in the pool, and the look leaves it out.
- How long somebody waits: only the order of times counts. Who gets a place late has the whole time for the first connect again, and so may hear of a failure long after its first deadline.
- What comes between a deadline and its alarm, which really rings up to a millisecond later and here at once.
- The pools of the other drivers.
