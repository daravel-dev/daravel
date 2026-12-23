# A model of the PostgreSQL pool

Runs `lib/src/database/postgres/pg_pool.dart` through every order of events, for a few callers and connections. It is for those who work on the pool. It does not make the pool "verified": it says something about the scenes in `play.dart`, and nothing about the rest.

`make.dart` copies the pool and `pg_alarm.dart` as they are. It replaces only the imports, by the simulated connection and clock of `sim.dart`, and the milliseconds by which a timer is rounded. `play.dart` has callers that use the pool as `postgres_driver.dart` does. Whatever takes time (a connect, a reset, a statement, an answer, the closing of a socket, the next deadline, `close()`) is an event, and `main.dart` tries each that can come next, from the start each time. In two scenes a caller also comes or leaves, or the pool closes, after any microtask of another event.

After each event:

- no connection has two owners, or an owner while reads share it, and nobody gets one as another left it;
- the pool counts as many places as it has connections, and not more than it may;
- nobody waits while a connection or a place is free, and a read not while there is room for it;
- of the lines that reads share, as many are kept as callers wait for a connection of their own;
- no place is promised to nobody.

And from there, once with everything ending well and once with nothing answering until every deadline is over:

- each caller gets a connection, or an error by its deadline, and nobody fails when all goes well;
- `close()` ends, with force also while callers are at work, and leaves no connection, no place and no timer.

```sh
cd packages/daravel
dart run test_models/pool/make.dart lib/src/database/postgres test_models/pool /tmp/pool
dart compile exe --enable-asserts /tmp/pool/main.dart -o /tmp/pool/model
/tmp/pool/model all        # every scene to its end: about 25 seconds
/tmp/pool/model compare    # see below: about 2 minutes
```

`test/database/postgres_pool_model_test.dart` runs it to 7 events, and with each fault of `make.dart` put into the pool: the model has to find every one. Two of them the pool really had.

States that look the same are tried once. Whether they are the same is not a matter of belief: `compare` takes every order that leads to a known look and compares all that can follow. Run it after a change of `look()`, of `sim.dart` or of a scene.

Not in it: the connection itself (`pg_connection.dart`: what a cancel, a reset or a lost server does there is assumed in `sim.dart`), its age and use as reasons to replace it, more than two connections, a read that is sent again on a connection of its own, a query whose time is over while it waits, how long somebody waits, and the pools of the other drivers.
