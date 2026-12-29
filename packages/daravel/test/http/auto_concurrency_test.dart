import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// A database pool as a driver serves one: its connections go to whoever
/// asks first, and every wait is reported to [ConnectionWaits].
final class _Pool {
  _Pool(this.size);

  final int size;
  int _taken = 0;
  final List<Completer<void>> _line = [];

  Future<void> use(Future<void> Function() query) async {
    final ended = ConnectionWaits.current?.begin(this, size);
    if (_taken == size) {
      final turn = Completer<void>();
      _line.add(turn);
      await turn.future;
    } else {
      _taken++;
    }
    ended?.call(connected: true);
    try {
      await query();
    } finally {
      if (_line.isEmpty) {
        _taken--;
      } else {
        _line.removeAt(0).complete();
      }
    }
  }
}

/// `HTTP_MAX_CONCURRENCY=auto`: the worker sets its own handler limit
/// (`ConcurrencyController` has the rules; here is how the engine applies
/// them).
void main() {
  late Application app;
  late ServerEngine engine;
  late HttpClient client;
  late MemoryHandler log;
  late List<String> started;
  late Map<String, Completer<void>> holds;
  late _Pool pool;
  late _Pool stuckPool;

  /// How many `/work` ran at once at most, since a test last set it to 0.
  late int mostAtOnce;

  /// How many `/work` and `/many` have answered.
  late int worked;

  /// The turn of `/aside`, which it has given up.
  late ConnectionWaits asideTurn;

  /// What one query of `/query/{name}` waits for.
  late Future<void> Function() query;

  Future<HttpClientResponse> get(String path) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    return request.close();
  }

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('condition not met within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> serve(ServeOptions options) async {
    engine = ServerEngine(
      app,
      options,
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(() {
      for (final hold in holds.values) {
        if (!hold.isCompleted) {
          hold.complete();
        }
      }
      return engine.stop();
    });
  }

  /// Sends `/hold/<prefix><n>` for n from 0, one after the other, so that
  /// they arrive in that order.
  Future<List<Future<HttpClientResponse>>> hold(
    int count, {
    String prefix = 'r',
    String route = 'hold',
  }) async {
    final answers = <Future<HttpClientResponse>>[];
    for (var n = 0; n < count; n++) {
      final before = engine.inFlight;
      answers.add(get('/$route/$prefix$n'));
      await waitFor(() => engine.inFlight == before + 1);
    }
    return answers;
  }

  /// Lets every handler finish, also those that start only now.
  Future<void> finish(List<Future<HttpClientResponse>> answers) async {
    final all = Future.wait(answers);
    var answered = false;
    unawaited(all.whenComplete(() => answered = true));
    while (!answered) {
      for (final hold in holds.values) {
        if (!hold.isCompleted) {
          hold.complete();
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    for (final answer in await all) {
      expect(answer.statusCode, 200);
      await answer.drain<void>();
    }
  }

  setUp(() async {
    started = <String>[];
    holds = <String, Completer<void>>{};
    pool = _Pool(4);
    stuckPool = _Pool(2);
    mostAtOnce = 0;
    worked = 0;
    var atOnce = 0;
    // Quick on every platform: no timer, whose steps can be 15 ms.
    query = () => Future<void>(() {});
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          health: '/up',
          api: (router) {
            router.get('/hold/{name}', (request) async {
              final name = request.routeParams['name']!;
              started.add(name);
              await (holds[name] = Completer<void>()).future;
              return name;
            });
            // Query after query, until the test lets it answer.
            router.get('/query/{name}', (request) async {
              final name = request.routeParams['name']!;
              started.add(name);
              final done = holds[name] = Completer<void>();
              while (!done.isCompleted) {
                await pool.use(query);
              }
              return name;
            });
            router.get('/quick', (_) => 'quick');
            // A few queries, and done. Twenty, so that a slow machine makes
            // the pool busy too: 50 requests a second are enough.
            router.get('/work', (_) async {
              mostAtOnce = max(mostAtOnce, ++atOnce);
              for (var n = 0; n < 20; n++) {
                await pool.use(query);
              }
              atOnce--;
              worked++;
              return 'work';
            });
            // Gives up its turn with its 100th connection, and stays.
            router.get('/aside', (_) async {
              final turn = asideTurn = ConnectionWaits.current!;
              for (var n = 0; n < 100; n++) {
                turn.begin(pool, 4)(connected: true);
              }
              await (holds['aside'] = Completer<void>()).future;
              return 'aside';
            });
            // A page with many queries, and done.
            router.get('/many', (_) async {
              for (var n = 0; n < 60; n++) {
                await pool.use(query);
              }
              worked++;
              return 'many';
            });
            // Query after query of a pool of its own that answers nobody.
            router.get('/stuck/{name}', (request) async {
              final name = request.routeParams['name']!;
              final done = holds[name] = Completer<void>();
              await stuckPool.use(() => done.future);
              return name;
            });
            // Asks a pool that gives up on it, three times.
            router.get('/gives-up', (_) async {
              for (var n = 0; n < 3; n++) {
                final ended = ConnectionWaits.current!.begin(pool, 4);
                await query();
                ended(connected: false);
              }
              return 'none';
            });
            // Answers while the query it started still waits.
            router.get('/leaves-a-query', (_) {
              unawaited(pool.use(query));
              return 'left';
            });
            router.get('/three-at-once', (_) async {
              await Future.wait([for (var n = 0; n < 3; n++) pool.use(query)]);
              return 'three';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    client = HttpClient()..maxConnectionsPerHost = 64;
    addTearDown(() => client.close(force: true));
  });

  const auto = ServeOptions(
    host: '127.0.0.1',
    port: 0,
    handleSignals: false,
    concurrency: HandlerConcurrency.auto(),
  );

  /// Keeps [clients] busy with [path], as a load of quick handlers does,
  /// until the function returned is called.
  Future<void> Function() work(int clients, {String path = '/work'}) {
    var busy = true;
    final done = Future.wait([
      for (var n = 0; n < clients; n++)
        () async {
          while (busy) {
            final answer = await get(path);
            expect(answer.statusCode, 200);
            await answer.drain<void>();
          }
        }(),
    ]);
    return () {
      busy = false;
      return done;
    };
  }

  /// Leaves the worker quiet with a limit of 6, as a load of quick
  /// handlers brings it to. Once more when a slow machine has doubled it
  /// before the load was over.
  Future<void> closeLimit() async {
    for (var n = 0; n < 20; n++) {
      final stop = work(24);
      await waitFor(() => engine.handlerLimit == 6);
      await stop();
      // A client has its answer a moment before the worker is done with the
      // request, and hold() counts the requests of the worker.
      await waitFor(() => engine.inFlight == 0);
      if (engine.handlerLimit == 6) {
        return;
      }
    }
    fail('the limit did not stay at 6');
  }

  test('starts open: every handler starts at once, as without a '
      'limit', () async {
    await serve(auto);
    expect(engine.handlerLimit, 65536);
    final answers = await hold(40);
    expect(engine.waitingRequests, 0);
    expect(started, [for (var n = 0; n < 40; n++) 'r$n']);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(engine.handlerLimit, 65536);
    expect(engine.handlerLimitDecreases, 0);
    expect(
      log.records.where((r) => r.message.contains('handlers at once')),
      isEmpty,
    );
    await finish(answers);
  });

  test('runs no more handlers than the pool can use, once they queue for '
      'it, and says so in the log', () async {
    await serve(auto);
    final stop = work(40);
    await waitFor(() => engine.handlerLimit! < 100);
    // Those that were in finish first: nothing is cut off. From then on
    // no more run than four connections can serve, and two to take the
    // next one given back. A slow machine may let some in for a moment, so
    // this asks for one stretch of 100 ms without.
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    var most = 0;
    while (most != 6) {
      expect(DateTime.now().isBefore(deadline), isTrue, reason: 'ran $most');
      await waitFor(() => engine.handlerLimit == 6);
      mostAtOnce = 0;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      most = mostAtOnce;
    }
    await waitFor(() => engine.waitingRequests > 20);
    await stop();
    final lines = [
      for (final record in log.records)
        if (record.message.contains('handlers at once')) record,
    ];
    expect(lines, hasLength(1), reason: 'one a minute at most');
    expect(lines.single.level, LogLevel.info);
    expect(
      lines.single.message,
      matches(
        RegExp(
          r'^This worker now runs at most \d+ handlers at once '
          r'\(HTTP_MAX_CONCURRENCY=auto\)$',
        ),
      ),
    );
  });

  test('handlers that only wait do not keep the requests behind them '
      'waiting: the limit goes up, and they start in their order', () async {
    await serve(auto);
    await closeLimit();
    final answers = await hold(10);
    await waitFor(() => started.length == 10);
    expect(
      engine.handlerLimit,
      inInclusiveRange(12, 192),
      reason: 'they came in by doubling it, not a second later',
    );
    expect(engine.waitingRequests, 0);
    expect(started, [for (var n = 0; n < 10; n++) 'r$n']);
    expect(
      log.records.where((r) => r.message.contains('handlers at once')),
      hasLength(1),
      reason: 'one line a minute, also when it doubled since',
    );
    await finish(answers);
  });

  test('stays within its bounds', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        concurrency: HandlerConcurrency.auto(min: 2, max: 6),
      ),
    );
    expect(engine.handlerLimit, 6);
    final answers = await hold(10);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(engine.handlerLimit, 6);
    expect(started, hasLength(6));
    expect(engine.waitingRequests, 4);
    await finish(answers);
  });

  test('handlers that run query after query keep no turn from the '
      'others', () async {
    await serve(auto);
    final stop = work(40);
    await waitFor(() => engine.handlerLimit! < 100);
    // More of them than the limit has turns, and none ends.
    final answers = [for (var n = 0; n < 12; n++) get('/query/long$n')];
    await waitFor(() => started.length == 12);
    for (var n = 0; n < 3; n++) {
      final before = worked;
      await waitFor(() => worked > before + 50);
    }
    expect(engine.handlerLimit, lessThan(100), reason: 'still held back');
    await stop();
    // Without the others nobody is held back, though twelve still queue
    // for four connections.
    await waitFor(() => engine.handlerLimit == 65536);
    expect(engine.handlersWaitingForConnection, 0);
    await finish(answers);
  });

  test('the first in line starts when a handler gives up its turn, whose '
      'queries still keep the pool in use', () async {
    final turns = <ConnectionWaits>[];
    engine = ServerEngine(
      app,
      auto,
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
      prepare: (_) => turns.add(ConnectionWaits.current!),
    );
    await engine.start();
    addTearDown(engine.stop);
    await closeLimit();
    turns.clear();
    final answers = [for (var n = 0; n < 12; n++) get('/hold/$n')];
    await waitFor(() => engine.waitingRequests > 0);
    final before = engine.waitingRequests;
    final turn = turns.first;
    for (var n = 0; n < 100; n++) {
      turn.begin(pool, 4)(connected: true);
    }
    expect(engine.waitingRequests, before - 1);

    // A pool nobody uses is forgotten when another one turns up.
    for (var n = 0; n < 15; n++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      turn.begin(pool, 4)(connected: true);
    }
    turn.begin(stuckPool, 2);
    expect(engine.handlersWaitingByPool, contains(pool));
    await finish(answers);
  });

  test(
    'a turn given back goes to nobody while more handlers run than the '
    'limit',
    retry: 2,
    () async {
      final turns = <ConnectionWaits>[];
      engine = ServerEngine(
        app,
        auto,
        kernel: app.kernel,
        logger: Logger(handlers: [MemoryHandler()]),
        prepare: (_) => turns.add(ConnectionWaits.current!),
      );
      await engine.start();
      addTearDown(engine.stop);
      final answers = await hold(10);
      // Six of the ten wait for a pool that the other four keep busy.
      for (final turn in turns.take(6)) {
        turn.begin(pool, 4);
      }
      for (final turn in turns.skip(6).toList()) {
        for (var n = 0; n < 90; n++) {
          turn.begin(pool, 4)(connected: true);
        }
      }
      await waitFor(() => engine.handlerLimit == 6);
      answers.addAll([for (var n = 0; n < 3; n++) get('/hold/late$n')]);
      await waitFor(() => engine.waitingRequests == 3);
      holds['r9']!.complete();
      expect((await answers[9]).statusCode, 200);
      expect(engine.handlerLimit, 6);
      expect(engine.waitingRequests, 3, reason: 'nine still run');
      await finish(answers);
    },
  );

  test('what HTTP_MAX_IN_FLIGHT refuses is no storm: who waits for a turn '
      'stays in line', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        concurrency: HandlerConcurrency.auto(),
        maxQueueDelay: Duration(milliseconds: 100),
        maxInFlight: 50,
      ),
    );
    await closeLimit();
    // Six at work, that ask no database, and all others in line.
    final held = [for (var n = 0; n < 50; n++) get('/hold/r$n')];
    await waitFor(() => engine.inFlight == 50);
    expect(engine.waitingRequests, greaterThan(30));
    await Future<void>.delayed(const Duration(milliseconds: 110));
    Future<int> refused() async {
      final answer = await get('/hold/no');
      await answer.drain<void>();
      return answer.statusCode;
    }

    expect(
      {
        ...await Future.wait([for (var n = 0; n < 150; n++) refused()]),
      },
      {503},
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await finish(held); // Each with 200.
  });

  test('the limit does not go up while nobody is in line', () async {
    await serve(auto);
    await closeLimit();
    final answers = await hold(1);
    final seen = <int>{};
    final watch = Stopwatch()..start();
    while (watch.elapsedMilliseconds < 400) {
      seen.add(engine.handlerLimit!);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // 65536 on a machine so slow that a second has passed.
    expect(seen.difference({6, 65536}), isEmpty);
    await finish(answers);
  });

  test('a page with many queries is not one of them: the limit stays when '
      'they all start together', () async {
    // A millisecond or more each, without a timer, whose steps can be
    // 15 ms: none has finished for several windows.
    query = () async {
      final watch = Stopwatch()..start();
      do {
        await Future<void>(() {});
      } while (watch.elapsedMicroseconds < 1000);
    };
    // How many connections a second the pool hands out must not depend on
    // the machine: from 1000 it is busy, and a slow one gives fewer. So a
    // handler that has given up its turn, and counts for nothing else,
    // takes 4000 a second, right before each reading of the engine.
    ConnectionWaits? aside;
    final clock = Stopwatch()..start();
    var given = 0;
    void hand() {
      final due = clock.elapsedMicroseconds * 4000 ~/ 1000000;
      for (; aside != null && given < due; given++) {
        aside.begin(pool, 4)(connected: true);
      }
    }

    await runZoned(
      () => serve(auto),
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, tick) =>
            parent.createPeriodicTimer(
              zone,
              period,
              period == ServerEngine.lagTick
                  ? (timer) {
                      hand();
                      tick(timer);
                    }
                  : tick,
            ),
      ),
    );
    final held = get('/aside');
    await waitFor(() => holds.containsKey('aside'));
    aside = asideTurn;
    expect(engine.handlersWithoutTurn, 1);

    final stop = work(40, path: '/many');
    // Both are counted in pages, which a slow machine only answers later.
    while (engine.handlerLimit! >= 100) {
      expect(worked, lessThan(400), reason: 'the limit has not come down');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final before = worked;
    final watch = Stopwatch()..start();
    while (watch.elapsedMilliseconds < 1500 || worked < before + 40) {
      expect(engine.handlerLimit, lessThan(1000));
      expect(engine.handlersWithoutTurn, 1, reason: 'no page gives up its own');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await stop();
    await finish([held]);
  });

  test('a handler gives up its turn with the 100th connection it is given, '
      'and what it waits for then no longer counts', () async {
    final turns = <ConnectionWaits>[];
    final answered = Completer<void>();
    engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        concurrency: HandlerConcurrency.auto(min: 1, max: 3),
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
      prepare: (_) {
        turns.add(ConnectionWaits.current!);
        return answered.future;
      },
    );
    await engine.start();
    addTearDown(engine.stop);
    final answers = [get('/quick')];
    await waitFor(() => turns.length == 1);
    final turn = turns.single;
    for (var n = 0; n < 98; n++) {
      turn.begin(pool, 4)(connected: true);
      turn.begin(pool, 4)(connected: false);
    }
    final ninetyNinth = turn.begin(pool, 4);
    final hundredth = turn.begin(pool, 4);
    final open = turn.begin(stuckPool, 2);
    ninetyNinth(connected: true);
    expect(engine.handlersWaitingForConnection, 1);
    expect(engine.handlersWaitingByPool, {pool: 1, stuckPool: 1});
    expect(engine.handlersWithoutTurn, 0);
    hundredth(connected: true);
    expect(engine.handlersWithoutTurn, 1);
    expect(engine.handlersWaitingForConnection, 0);
    expect(engine.handlersWaitingByPool, {pool: 0, stuckPool: 0});
    open(connected: true);
    turn.begin(pool, 4);
    expect(engine.handlersWaitingForConnection, 0);
    expect(engine.handlersWaitingByPool, {pool: 0, stuckPool: 0});

    // It still counts for the upper bound, which always holds.
    answers.addAll([for (var n = 0; n < 4; n++) get('/quick')]);
    await waitFor(() => engine.waitingRequests == 2);
    expect(turns, hasLength(3));
    for (var n = 0; n < 100; n++) {
      turns[1].begin(pool, 4)(connected: true);
    }
    expect(engine.handlersWithoutTurn, 2);
    expect(turns, hasLength(3));
    answered.complete();
    for (final answer in answers) {
      await (await answer).drain<void>();
    }
    expect(engine.handlersWithoutTurn, 0);
    expect(engine.handlersWaitingForConnection, 0);
    expect(engine.handlersWaitingByPool, {pool: 0, stuckPool: 0});

    // And the places of the two that gave theirs up are free again, once.
    turns.clear();
    final held = [for (var n = 0; n < 5; n++) get('/hold/$n')];
    await waitFor(() => engine.waitingRequests == 2);
    expect(turns, hasLength(3));
    await finish(held);
  });

  test('a pool that answers nobody takes no turns from the requests of a '
      'busy one', () async {
    await serve(auto);
    final stuck = await hold(20, route: 'stuck');
    final stop = work(40);
    await waitFor(() => engine.handlerLimit! < 100);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // On a busy machine there are moments in which no handler waits for the
    // pool. The limit doubles then, until the pool has a queue again: what is
    // looked at is a time without such a moment, and with work done in it.
    for (var attempt = 1; ; attempt++) {
      mostAtOnce = 0;
      var highest = 0;
      final done = worked + 40;
      final watch = Stopwatch()..start();
      while (watch.elapsedMilliseconds < 300 || worked < done) {
        final limit = engine.handlerLimit!;
        // Twenty that are stuck, and six that work: never fewer.
        expect(limit, greaterThanOrEqualTo(25));
        highest = max(highest, limit);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      if (highest <= 27 && mostAtOnce <= 7) {
        expect(mostAtOnce, greaterThanOrEqualTo(5));
        break;
      }
      expect(attempt, lessThan(20), reason: '$highest, $mostAtOnce at once');
    }
    await stop();
    await finish(stuck);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a pool whose queries are slow keeps no request waiting that needs '
      'no connection', () async {
    final slow = Completer<void>();
    query = () async {
      await slow.future;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    };
    await serve(auto);
    final answers = await hold(40, route: 'query');
    final quick = await get('/quick').timeout(const Duration(seconds: 2));
    expect(quick.statusCode, 200);
    await quick.drain<void>();
    expect(engine.handlersWaitingForConnection, greaterThan(30));
    expect(engine.handlerLimitDecreases, 0);
    slow.complete();
    await finish(answers);
  });

  test('a pool that gives up on everyone is not a busy one', () async {
    await serve(auto);
    // Thousands of waits a second end here, none with a connection: a
    // database that answers nobody, under load.
    final stop = work(40, path: '/gives-up');
    await waitFor(() => engine.handlersWaitingForConnection > 10);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(engine.handlerLimitDecreases, 0);
    expect(engine.handlerLimit, 65536);
    await stop();
  });

  test('a handler that waits for a request of its own worker gets its '
      'answer while the pool is held', () async {
    // Every connection is held by a handler that asks the worker itself.
    query = () async {
      final answer = await get('/quick');
      await answer.drain<void>();
    };
    await serve(auto);
    // Not hold(): the requests of the handlers come and go meanwhile.
    final answers = [for (var n = 0; n < 16; n++) get('/query/r$n')];
    await waitFor(() => holds.length == 16);
    for (final hold in holds.values) {
      hold.complete();
    }
    await finish(answers).timeout(const Duration(seconds: 4));
  });

  test('a worker that has nothing to do opens again', () async {
    await serve(auto);
    await closeLimit();
    expect(engine.handlersWaitingByPool, hasLength(1));
    // Not in a short rest: the limit it has found stays for the next wave.
    final rest = Stopwatch()..start();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    if (rest.elapsed < const Duration(milliseconds: 500)) {
      expect(engine.handlerLimit, lessThan(65536));
    }
    await waitFor(() => !engine.lagTimerActive);
    expect(engine.handlerLimit, 65536);
    expect(engine.handlersWaitingByPool, isEmpty, reason: 'nor its history');
  });

  test('counts a handler once, however many queries it has going, and no '
      'query it left behind', () async {
    final held = Completer<void>();
    query = () async {
      await held.future;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    };
    await serve(auto);
    final holding = await hold(4, route: 'query');
    expect(engine.handlersWaitingForConnection, 0);

    final three = get('/three-at-once');
    await waitFor(() => engine.handlersWaitingForConnection == 1);

    final left = await get('/leaves-a-query');
    expect(left.statusCode, 200);
    await left.drain<void>();
    expect(engine.handlersWaitingForConnection, 1);

    held.complete();
    await (await three).drain<void>();
    await waitFor(() => engine.handlersWaitingForConnection == 0);
    await finish(holding);
    expect(engine.handlersWaitingForConnection, 0);
  });

  test('a handler its request timeout cut off no longer counts', () async {
    final held = Completer<void>();
    query = () async {
      await held.future;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    };
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        requestTimeout: Duration(milliseconds: 300),
        concurrency: HandlerConcurrency.auto(),
      ),
    );
    // Four hold the pool, the fifth waits; all are cut off.
    final answers = await hold(5, route: 'query');
    expect(engine.handlersWaitingForConnection, 1);
    for (final answer in answers) {
      final response = await answer;
      expect(response.statusCode, 503);
      await response.drain<void>();
    }
    expect(engine.handlersWaitingForConnection, 0);
    for (final hold in holds.values) {
      hold.complete();
    }
    held.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(engine.handlersWaitingForConnection, 0);
  });

  test('a wait ends once, however often the driver says so', () async {
    ConnectionWaits? turn;
    final inside = Completer<void>();
    engine = ServerEngine(
      app,
      auto,
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
      prepare: (_) {
        turn = ConnectionWaits.current;
        return inside.future;
      },
    );
    await engine.start();
    addTearDown(engine.stop);
    final answer = get('/quick');
    await waitFor(() => turn != null);
    final first = turn!.begin(pool, 4);
    final second = turn!.begin(pool, 4);
    expect(engine.handlersWaitingForConnection, 1);
    expect(engine.handlersWaitingByPool, {pool: 1});
    first(connected: true);
    first(connected: false);
    expect(engine.handlersWaitingForConnection, 1, reason: 'the second waits');
    expect(engine.handlersWaitingByPool, {pool: 1});
    second(connected: true);
    expect(engine.handlersWaitingForConnection, 0);
    expect(engine.handlersWaitingByPool, {pool: 0});
    second(connected: false);
    expect(engine.handlersWaitingForConnection, 0);
    // One wait of another pool is still open when the handler answers.
    final other = turn!.begin(stuckPool, 2);
    expect(engine.handlersWaitingForConnection, 1);
    expect(engine.handlersWaitingByPool, {pool: 0, stuckPool: 1});
    inside.complete();
    await (await answer).drain<void>();
    expect(engine.handlersWaitingForConnection, 0);
    expect(engine.handlersWaitingByPool, {pool: 0, stuckPool: 0});
    other(connected: true);
    expect(engine.handlersWaitingByPool, {pool: 0, stuckPool: 0});

    // Another request, which answers with no wait open, and then asks.
    turn = null;
    await (await get('/quick')).drain<void>();
    turn!.begin(pool, 4);
    expect(engine.handlersWaitingForConnection, 0, reason: 'it is over');
    expect(engine.handlersWaitingByPool, {pool: 0, stuckPool: 0});
  });

  test('keeps count of no pool that was closed long ago', () async {
    await serve(auto);
    // An application with a pool for every tenant, under load all along.
    final busy = await hold(1);
    for (var n = 0; n < 6; n++) {
      pool = _Pool(1);
      await (await get('/work')).drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 160));
    }
    expect(engine.handlersWaitingByPool.length, lessThanOrEqualTo(2));
    await finish(busy);
  });

  test('a refusal names the limit of that moment', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxQueueDelay: Duration(milliseconds: 60),
        concurrency: HandlerConcurrency.auto(min: 1, max: 2),
      ),
    );
    final answers = await hold(3);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final refused = await get('/quick');
    expect(refused.statusCode, 503);
    await refused.drain<void>();
    expect(
      log.records.map((r) => r.message),
      contains(contains('(HTTP_MAX_CONCURRENCY=auto:1-2, now 2)')),
    );
    await finish(answers);
  });

  test('what prepares a request counts as its handler', () async {
    ConnectionWaits? seen;
    engine = ServerEngine(
      app,
      auto,
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
      prepare: (_) => seen = ConnectionWaits.current,
    );
    await engine.start();
    addTearDown(engine.stop);
    await (await get('/quick')).drain<void>();
    expect(seen, isNotNull);
    seen = null;
    await (await get('/up')).drain<void>();
    expect(seen, isNull, reason: 'a health probe takes no turn');
  });

  test('measures without HTTP_MAX_QUEUE_DELAY, and refuses nothing', () async {
    await serve(auto);
    expect(engine.lagTimerActive, isFalse);
    final answers = await hold(2);
    expect(engine.lagTimerActive, isTrue);
    expect(engine.queueDelay, Duration.zero);
    await finish(answers);
    expect(engine.shedRequests, 0);
  });

  test('a fixed limit stays what it was', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 2,
      ),
    );
    expect(engine.handlerLimit, 2);
    final answers = await hold(5);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(engine.handlerLimit, 2);
    expect(started, hasLength(2));
    expect(engine.lagTimerActive, isFalse);
    await finish(answers);
  });

  group('a limit that a busy pool holds', () {
    ServeOptions shedding(
      Duration delay, {
      HandlerConcurrency concurrency = const HandlerConcurrency.auto(),
    }) => ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
      maxQueueDelay: delay,
      concurrency: concurrency,
    );

    /// Serves with [delay] and a limit of 26 that keeps every further
    /// request in line: of the 30 handlers at work six wait for a pool that
    /// the others keep busy, with 600 connections a second for three
    /// seconds. The answers of those 30.
    Future<List<Future<HttpClientResponse>>> held(Duration delay) async {
      final turns = <ConnectionWaits>[];
      engine = ServerEngine(
        app,
        shedding(delay),
        kernel: app.kernel,
        logger: Logger(handlers: [log = MemoryHandler()]),
        prepare: (_) => turns.add(ConnectionWaits.current!),
      );
      await engine.start();
      addTearDown(engine.stop);
      final answers = await hold(30);
      for (final turn in turns.take(6)) {
        turn.begin(pool, 4);
      }
      final others = turns.sublist(6);
      final clock = Stopwatch()..start();
      var given = 0.0;
      var lastMs = 0;
      final feed = Timer.periodic(const Duration(milliseconds: 5), (_) {
        final before = given.floor();
        final nowMs = clock.elapsedMilliseconds;
        given += (nowMs - lastMs) * (engine.handlerLimit == 65536 ? 1.5 : 0.6);
        lastMs = nowMs;
        // Below a hundred each: then it would go on without a turn.
        for (var n = before; n < given.floor() && n < 24 * 95; n++) {
          others[n % 24].begin(pool, 4)(connected: true);
        }
      });
      addTearDown(feed.cancel);
      await waitFor(() => engine.handlerLimit == 26);
      return answers;
    }

    test('a stop lets everyone in: nobody moves the limit any more', () async {
      // The pool that the others keep busy holds the limit: nothing but the
      // stop opens it.
      final answers = await held(const Duration(seconds: 30));
      answers.add(get('/hold/late'));
      await waitFor(() => engine.waitingRequests == 1);
      expect(engine.handlerLimit, 26);
      final stopped = engine.stop();
      expect(engine.handlerLimit, 65536, reason: 'at once');
      await waitFor(() => started.contains('late'));
      expect(engine.waitingRequests, 0);
      await finish(answers);
      await stopped;
    });

    test(
      'refuses nobody for the time in line that the limit itself '
      'makes',
      retry: 2,
      () async {
        final answers = await held(const Duration(milliseconds: 400));
        answers.add(get('/hold/late'));
        await waitFor(() => engine.waitingRequests == 1);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(engine.handlerLimit, 26);
        expect(engine.waitingRequests, 1);
        // A handler asks the pool many times; its request waits in line for
        // all of them at once, which no query does.
        expect(engine.queueDelay, lessThan(const Duration(milliseconds: 400)));
        answers.add(get('/hold/later'));
        await waitFor(() => engine.waitingRequests == 2);
        await finish(answers);
        expect(engine.shedRequests, 0);
      },
    );

    test(
      'refuses requests once a query would wait too long without the '
      'limit, and says why',
      retry: 2,
      () async {
        final answers = await held(const Duration(milliseconds: 200));
        // 120 requests that wait are 200 ms of the pool.
        final many = HttpClient()..maxConnectionsPerHost = 400;
        addTearDown(() => many.close(force: true));
        final late = [
          for (var n = 0; n < 300; n++)
            () async {
              final request = await many.getUrl(
                Uri.parse('http://127.0.0.1:${engine.port}/quick'),
              );
              final answer = await request.close();
              await answer.drain<void>();
              return answer.statusCode;
            }(),
        ];
        final why = RegExp(
          r'^Load shedding: a query would wait \d+ms for a database '
          r'connection if nobody were in line, where (\d+) requests are '
          r'\(HTTP_MAX_CONCURRENCY=auto, now 26\) '
          r'\(HTTP_MAX_QUEUE_DELAY=200ms\)',
        );
        // One line a second at most, and another queue may have had it.
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (!log.records.any((r) => why.hasMatch(r.message)) &&
            DateTime.now().isBefore(deadline)) {
          late.add(
            get('/quick').then((answer) async {
              await answer.drain<void>();
              return answer.statusCode;
            }),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        final lines = [for (final r in log.records) r.message];
        expect(lines, contains(matches(why)));
        // As many as the line had then: it can be empty by now.
        final inLine = lines.map(why.firstMatch).nonNulls.first[1]!;
        expect(int.parse(inLine), greaterThan(50));
        await finish(answers);
        expect(await Future.wait(late), contains(503));
      },
    );

    test('counts the time in line at an upper bound of your own, as with '
        'a number', () async {
      await serve(
        shedding(
          const Duration(milliseconds: 100),
          concurrency: const HandlerConcurrency.auto(min: 2, max: 4),
        ),
      );
      final answers = await hold(5);
      await waitFor(
        () => engine.queueDelay > const Duration(milliseconds: 100),
      );
      final refused = await get('/quick');
      expect(refused.statusCode, 503);
      await refused.drain<void>();
      await finish(answers);
    });

    test('also when handlers that gave up their turn fill it', () async {
      final turns = <ConnectionWaits>[];
      engine = ServerEngine(
        app,
        shedding(
          const Duration(milliseconds: 100),
          concurrency: const HandlerConcurrency.auto(min: 2, max: 6),
        ),
        kernel: app.kernel,
        logger: Logger(handlers: [MemoryHandler()]),
        prepare: (_) => turns.add(ConnectionWaits.current!),
      );
      await engine.start();
      addTearDown(engine.stop);
      final answers = await hold(6);
      for (var n = 0; n < 100; n++) {
        turns.first.begin(pool, 4)(connected: true);
      }
      expect(engine.handlersWithoutTurn, 1);
      answers.add(get('/hold/late'));
      await waitFor(
        () => engine.queueDelay > const Duration(milliseconds: 100),
      );
      await finish(answers);
    });
  });

  test('HandlerConcurrency.fixed is that fixed limit', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        concurrency: HandlerConcurrency.fixed(3),
      ),
    );
    expect(engine.handlerLimit, 3);
  });

  test('with both given, concurrency is the one that applies', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 8,
        concurrency: HandlerConcurrency.off(),
      ),
    );
    expect(engine.handlerLimit, isNull);
  });

  test('without a limit there is none to report', () async {
    await serve(
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
    );
    expect(engine.handlerLimit, isNull);
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        concurrency: HandlerConcurrency.off(),
      ),
    );
    expect(engine.handlerLimit, isNull);
  });

  group('HandlerConcurrency', () {
    test('reads what HTTP_MAX_CONCURRENCY may hold, and writes it back', () {
      for (final (text, mode) in const [
        ('off', HandlerConcurrency.off()),
        ('16', HandlerConcurrency.fixed(16)),
        ('auto', HandlerConcurrency.auto()),
        ('auto:8-64', HandlerConcurrency.auto(min: 8, max: 64)),
        ('auto:4-256', HandlerConcurrency.auto(max: 256)),
        ('auto:1-1000000', HandlerConcurrency.auto(min: 1, max: 1000000)),
        (
          'auto:1-9223372036854775807',
          HandlerConcurrency.auto(min: 1, max: 0x7fffffffffffffff),
        ),
      ]) {
        expect(HandlerConcurrency.parse(text), mode, reason: text);
        expect('$mode', text);
      }
      expect(HandlerConcurrency.parse('0'), const HandlerConcurrency.off());
      expect(
        HandlerConcurrency.parse(' AUTO '),
        const HandlerConcurrency.auto(),
      );
      expect(
        HandlerConcurrency.parse('auto:4-65536'),
        const HandlerConcurrency.auto(),
      );
    });

    test('tells the three apart', () {
      expect(const HandlerConcurrency.off().isOff, isTrue);
      expect(const HandlerConcurrency.off().isAuto, isFalse);
      expect(const HandlerConcurrency.fixed(8).isOff, isFalse);
      expect(const HandlerConcurrency.fixed(8).isAuto, isFalse);
      expect(const HandlerConcurrency.fixed(8).limit, 8);
      expect(const HandlerConcurrency.auto().isAuto, isTrue);
      expect(const HandlerConcurrency.auto().isOff, isFalse);
      expect(const HandlerConcurrency.auto().min, 4);
      expect(const HandlerConcurrency.auto().max, 65536);
    });

    test('refuses anything else, naming the variable', () {
      for (final text in [
        '-1',
        'auto:0-8',
        'auto:9-8',
        'auto:8',
        'auto:8-',
        'auto-8-64',
        'automatic',
        'sixteen',
        '',
        'auto:1-99999999999999999999',
      ]) {
        expect(
          () => HandlerConcurrency.parse(text),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.name,
              'name',
              'HTTP_MAX_CONCURRENCY',
            ),
          ),
          reason: text,
        );
      }
    });
  });

  group('ServeOptions.fromEnv', () {
    ServeOptions options(String? value) =>
        ServeOptions.fromEnv(Env.fromMap({'HTTP_MAX_CONCURRENCY': ?value}));

    test('reads auto and its bounds', () {
      expect(options('auto').concurrency, const HandlerConcurrency.auto());
      expect(options('auto').maxConcurrency, isNull);
      expect(
        options('Auto:8-64').concurrency,
        const HandlerConcurrency.auto(min: 8, max: 64),
      );
    });

    test('a number and off leave concurrency unset', () {
      expect(options('16').concurrency, isNull);
      expect(options('16').maxConcurrency, 16);
      expect(options('off').concurrency, isNull);
      expect(options('off').maxConcurrency, isNull);
    });

    test('refuses bounds that cannot hold', () {
      expect(() => options('auto:0-8'), throwsArgumentError);
      expect(() => options('auto:9-8'), throwsArgumentError);
      expect(() => options('automatic'), throwsArgumentError);
    });

    test('an argument wins over the environment', () {
      final env = Env.fromMap(const {'HTTP_MAX_CONCURRENCY': 'auto'});
      expect(ServeOptions.fromEnv(env, maxConcurrency: 8).concurrency, isNull);
      expect(ServeOptions.fromEnv(env, maxConcurrency: 8).maxConcurrency, 8);
      expect(ServeOptions.fromEnv(env, maxConcurrency: 0).concurrency, isNull);
      expect(
        ServeOptions.fromEnv(
          env,
          concurrency: const HandlerConcurrency.off(),
        ).concurrency,
        isNull,
      );
      final fixed = ServeOptions.fromEnv(
        env,
        concurrency: const HandlerConcurrency.fixed(8),
      );
      expect(fixed.concurrency, isNull);
      expect(fixed.maxConcurrency, 8);
      expect(
        ServeOptions.fromEnv(
          Env.fromMap(const {'HTTP_MAX_CONCURRENCY': '8'}),
          concurrency: const HandlerConcurrency.auto(min: 2, max: 9),
        ).concurrency,
        const HandlerConcurrency.auto(min: 2, max: 9),
      );
    });

    test('refuses both arguments at once', () {
      expect(
        () => ServeOptions.fromEnv(
          Env.fromMap(const {}),
          maxConcurrency: 8,
          concurrency: const HandlerConcurrency.auto(),
        ),
        throwsArgumentError,
      );
    });
  });

  test('bounds that cannot hold are refused by whatever takes them, also '
      'without assertions, as in a compiled server', () async {
    if (dartIoOnly('runs a file of packages/daravel') case final why?) {
      markTestSkipped(why);
      return;
    }
    final run = await Process.run(Platform.resolvedExecutable, [
      'test/http/support/unchecked_bounds.dart',
    ]);
    expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
    expect(const LineSplitter().convert('${run.stdout}'), [
      for (final bad in ['0--1', '0-5', '8-4', '0', '-3'])
        for (final taker in ['fromEnv', 'serveWith', 'engine'])
          '$taker refused $bad',
    ]);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('Application.serveWith refuses both arguments before the '
      'application is built', () async {
    var built = false;
    await expectLater(
      Application.serveWith(
        () {
          built = true;
          return app;
        },
        maxConcurrency: 8,
        concurrency: const HandlerConcurrency.auto(),
      ),
      throwsArgumentError,
    );
    expect(built, isFalse);
  });
}
