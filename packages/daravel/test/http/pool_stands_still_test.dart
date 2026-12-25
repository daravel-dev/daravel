import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A database pool as a driver serves one: its connections go to whoever
/// asks first, and every wait is told to [ConnectionWaits] as the drivers of
/// PostgreSQL and MySQL tell it.
final class _Pool {
  _Pool(this.size);

  final int size;
  int _taken = 0;
  final List<Completer<void>> _line = [];

  /// How many asked it for a connection.
  int asked = 0;

  int get waiting => _line.length;

  /// Its connections are gone, and new ones are not to be had.
  void lose() => _taken = size;

  /// Tells everybody in line that there is none for them, as
  /// `DB_CONNECT_TIMEOUT` does.
  void giveUp() {
    for (final turn in _line) {
      turn.completeError(TimeoutException('no connection'));
    }
    _line.clear();
  }

  Future<void> use(Future<void> Function() query) async {
    final ended = ConnectionWaits.current?.begin(this, size);
    asked++;
    if (_taken == size) {
      final turn = Completer<void>();
      _line.add(turn);
      try {
        await turn.future;
      } on TimeoutException {
        ended?.call(connected: false);
        rethrow;
      }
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

/// With `HTTP_MAX_QUEUE_DELAY`, a request that would ask a pool that hands
/// out nothing is refused at once: a wait that is not over yet counts.
void main() {
  late Application app;
  late ServerEngine engine;
  late HttpClient client;
  late _Pool pool;
  late _Pool other;

  /// Completes when the database answers again.
  late Completer<void> frozen;

  /// The requests for a page that the pool had no room for.
  late int refusedByPool;

  /// Set for a database that takes this long for each query.
  Duration? slow;

  Future<void> query() => switch (slow) {
    final time? => Future<void>.delayed(time),
    null => frozen.future,
  };

  Future<({int status, String? retryAfter, int ms})> get(String path) async {
    final clock = Stopwatch()..start();
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    final response = await request.close();
    await response.drain<void>();
    return (
      status: response.statusCode,
      retryAfter: response.headers.value('retry-after'),
      ms: clock.elapsedMilliseconds,
    );
  }

  Future<void> waitFor(bool Function() condition) async {
    final clock = Stopwatch()..start();
    while (!condition()) {
      if (clock.elapsed > const Duration(seconds: 5)) {
        fail('condition not met within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> serve({
    HandlerConcurrency? concurrency = const HandlerConcurrency.auto(),
    int? maxConcurrency,
    Duration? delay = const Duration(milliseconds: 100),
  }) async {
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxQueueDelay: delay,
        concurrency: concurrency,
        maxConcurrency: maxConcurrency,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await engine.start();
    addTearDown(() async {
      if (!frozen.isCompleted) {
        frozen.complete();
      }
      await engine.stop();
    });
  }

  /// The isolate goes round for half a second, longer than the limit and a
  /// burst's 200 ms. A time in which the machine stood still is none of it: the
  /// server does not hold that against the pool.
  Future<void> halfASecond() async {
    for (var n = 0; n < 100; n++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// [count] users who open a page while the database answers nobody, one
  /// after the other.
  ///
  /// Until all of them are there, who is refused comes again: a machine that
  /// falls behind for longer than the limit while they come refuses some, as
  /// it should, and that is not what these tests are about.
  Future<List<Future<({int status, String? retryAfter, int ms})>>> users(
    int count,
  ) async {
    var areThere = false;
    Future<({int status, String? retryAfter, int ms})> user() async {
      while (true) {
        final page = await get('/page');
        if (page.status != 503 || areThere) {
          return page;
        }
      }
    }

    final pages = [for (var n = 0; n < count; n++) user()];
    await waitFor(() => engine.inFlight >= count);
    areThere = true;
    return pages;
  }

  setUp(() async {
    pool = _Pool(4);
    other = _Pool(4);
    frozen = Completer<void>();
    slow = null;
    refusedByPool = 0;
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          health: '/up',
          api: (router) {
            router.get('/page', (_) async {
              try {
                await pool.use(query);
              } on PoolExhaustedException {
                refusedByPool++;
                rethrow;
              }
              return 'page';
            });
            // Two queries, the second long after the pool stood still.
            router.get('/two', (_) async {
              await pool.use(() => Future<void>(() {}));
              await Future<void>.delayed(const Duration(milliseconds: 600));
              await pool.use(query);
              return 'two';
            });
            // One query after the other.
            router.get('/many', (_) async {
              for (var n = 0; n < 4; n++) {
                await pool.use(() => Future<void>(() {}));
              }
              return 'many';
            });
            router.get('/cached', (_) => 'cached');
            // As many tenants as asked for, each with a database of its own.
            router.get('/tenants/{count}', (request) async {
              for (var n = int.parse(request.param('count')!); n > 0; n--) {
                await _Pool(2).use(() async {});
              }
              return 'tenants';
            });
            router.get('/elsewhere', (_) async {
              await other.use(() => Future<void>(() {}));
              return 'elsewhere';
            });
            // One user's report: twelve queries side by side.
            router.get('/report', (_) async {
              await Future.wait([for (var n = 0; n < 12; n++) pool.use(query)]);
              return 'report';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    client = HttpClient()..maxConnectionsPerHost = 200;
    addTearDown(() => client.close(force: true));
  });

  for (final (name, concurrency, number) in [
    ('auto', const HandlerConcurrency.auto(), null),
    ('a number', null, 40),
    ('no handler limit', null, null),
  ]) {
    test('$name: a database that answers nobody. Who comes after the first '
        'is refused at once, 503 with Retry-After, and served again as soon '
        'as it answers', () async {
      await serve(concurrency: concurrency, maxConcurrency: number);
      final first = await users(12);
      // Four hold a connection and eight wait.
      await halfASecond();
      final asked = pool.asked;
      for (var n = 0; n < 5; n++) {
        final refused = await get('/page');
        expect(refused.status, 503);
        expect(refused.retryAfter, anyOf('1', '2', '3'));
        expect(refused.ms, lessThan(400));
      }
      expect(pool.asked, asked, reason: 'nobody else joined the line');
      expect((await get('/up')).status, 200);
      expect(
        (await get('/cached')).status,
        200,
        reason: 'a page that asks no database is no part of it',
      );
      expect((await get('/elsewhere')).status, 200);

      frozen.complete();
      expect({for (final page in await Future.wait(first)) page.status}, {200});
      await waitFor(() => engine.inFlight == 0);
      expect((await get('/page')).status, 200);
    });
  }

  test('a database that is slow: a few wait, the others are refused, and '
      'those who wait are answered', () async {
    slow = const Duration(milliseconds: 250);
    await serve();
    // 100 requests a second for a pool that has 16 connections to give.
    final answers = <Future<({int status, String? retryAfter, int ms})>>[];
    for (var n = 0; n < 200; n++) {
      answers.add(get('/page'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final all = await Future.wait(answers);
    final late = all.skip(100);
    expect({for (final answer in all) answer.status}, {200, 503});
    expect(late.where((answer) => answer.status == 200), isNotEmpty);
    // Four connections for who waits, four times over.
    for (final answer in late) {
      expect(answer.ms, lessThan(1500));
    }
  });

  test("one user's slow report that holds every connection makes nobody "
      'refused: the others wait for it', () async {
    await serve();
    final report = get('/report');
    await waitFor(() => pool.asked == 12);
    final others = await users(8);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final late = get('/page');
    await waitFor(() => pool.asked == 21);
    expect((await get('/cached')).status, 200);
    frozen.complete();
    final answers = await Future.wait([report, late, ...others]);
    expect({for (final answer in answers) answer.status}, {200});
  });

  test('a request that had the last connections and is done holds none: the '
      'pool is not its own', () async {
    await serve();
    expect((await get('/many')).status, 200);
    pool.lose();
    final first = await users(12);
    await halfASecond();
    final late = get('/page').then((answer) => answer.status);
    expect(
      await late.timeout(const Duration(seconds: 2), onTimeout: () => 0),
      503,
    );
    pool.giveUp();
    await Future.wait(first);
  });

  test('a few users who wait are no storm: fewer than the pool has '
      'connections', () async {
    await serve();
    final first = await users(7);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final late = get('/page');
    await waitFor(() => pool.asked == 8);
    frozen.complete();
    final answers = await Future.wait([...first, late]);
    expect({for (final answer in answers) answer.status}, {200});
  });

  test('a request that was given a connection before goes on: what it did '
      'would be for nothing', () async {
    await serve();
    final two = get('/two');
    await waitFor(() => pool.asked == 1);
    final first = await users(12);
    await halfASecond();
    expect((await get('/page')).status, 503);
    await waitFor(() => pool.asked == 14);
    frozen.complete();
    expect((await two).status, 200);
    await Future.wait(first);
  });

  test('a line that has ended is over: those who come next may ask, and wait '
      'as long as the first did before anybody is refused', () async {
    await serve();
    final first = await users(12);
    await halfASecond();
    expect((await get('/page')).status, 503);
    pool.giveUp();
    // As many as the pool has connections, right away.
    await waitFor(() => engine.inFlight == 4);
    final next = [for (var n = 0; n < 4; n++) get('/page')];
    await waitFor(() => pool.waiting == 4);
    final one = get('/page');
    await waitFor(() => engine.inFlight == 9);
    expect(pool.waiting, 5, reason: 'nobody was refused');
    frozen.complete();
    await Future.wait(first);
    expect(
      {
        for (final page in await Future.wait([...next, one])) page.status,
      },
      {200},
    );
  });

  test('an isolate that stood still, for longer than the limit and a burst\'s '
      '200 ms, refuses nobody for it: the pool did not', () async {
    slow = const Duration(milliseconds: 20);
    await serve(delay: const Duration(milliseconds: 400));
    await Future.wait([for (var n = 0; n < 24; n++) get('/cached')]);
    final line = [for (var n = 0; n < 24; n++) get('/page')];
    await waitFor(() => pool.asked == 24);
    // The server has looked at the line.
    await Future<void>.delayed(const Duration(milliseconds: 10));
    sleep(const Duration(milliseconds: 800));
    // Until its timer has run, the loop itself is behind, and refuses.
    await waitFor(() => engine.queueDelay < const Duration(milliseconds: 400));
    expect(pool.waiting, greaterThan(4));
    expect((await get('/page')).status, 200);
    expect({for (final page in await Future.wait(line)) page.status}, {200});
  });

  test('a long line that moves refuses nobody whose turn comes soon', () async {
    slow = const Duration(milliseconds: 40);
    // Their connections first: else they come as fast as the system connects,
    // and who comes when the line has stood for 0.7 seconds, with 100 others
    // before him, is refused as he should be.
    await serve(delay: const Duration(milliseconds: 500));
    await Future.wait([for (var n = 0; n < 160; n++) get('/cached')]);
    final shed = engine.shedRequests;
    // A machine that needs more than the limit to read them all refuses some
    // before they ask the pool. That is the loop's rule, which counts them, and
    // they come again.
    var refused = 0;
    Future<int> served() async {
      while (true) {
        final page = await get('/page');
        if (page.status == 200) {
          return page.ms;
        }
        expect((page.status, refusedByPool), (503, 0));
        refused++;
      }
    }

    // 160 at 100 a second: the last waits for 1.6 seconds.
    final burst = [for (var n = 0; n < 160; n++) served()];
    // How long it gets depends on how fast they come: some are answered by
    // the time the last has. 80 wait for longer than the limit already.
    await waitFor(() => pool.waiting > 80);
    await waitFor(() => pool.waiting < 20);
    expect(pool.waiting, greaterThan(4));
    final late = await served();
    final longest = (await Future.wait(burst)).reduce(math.max);
    // Less than 20 were before him, and 159 before the last of the burst.
    expect(late, lessThan(longest ~/ 2));
    expect(refusedByPool, 0);
    expect(refused, engine.shedRequests - shed);
  });

  for (final (name, number) in [('a number', 40), ('no handler limit', null)]) {
    test('$name: 10,000 tenants, each with a pool of its own, leave nothing '
        'behind', () async {
      await serve(concurrency: null, maxConcurrency: number);
      // Somebody is served all along, so the worker never rests.
      final page = get('/page');
      await waitFor(() => pool.asked == 1);
      for (var n = 0; n < 100; n++) {
        expect((await get('/tenants/100')).status, 200);
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(engine.lagTimerActive, isTrue);
      expect(engine.handlersWaitingByPool, {pool: 0});
      frozen.complete();
      expect((await page).status, 200);
    });
  }

  test('without HTTP_MAX_QUEUE_DELAY everybody waits', () async {
    await serve(delay: null);
    final first = await users(12);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final late = get('/page');
    await waitFor(() => pool.asked == 13);
    frozen.complete();
    final answers = await Future.wait([...first, late]);
    expect({for (final answer in answers) answer.status}, {200});
  });
}
