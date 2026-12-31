import 'package:daravel/src/http/concurrency_controller.dart';
import 'package:test/test.dart';

void main() {
  const open = ConcurrencyController.defaultMax;
  late ConcurrencyController controller;
  late PoolUse pool;
  late List<PoolUse> pools;
  late int ms;

  /// What a worker reads for [forMs], every 5 ms, whose [pool] hands out
  /// [perSecond] connections a second. [elsewhere] handlers wait for another
  /// pool only. The limit at the end.
  int read({
    int forMs = 50,
    int running = 0,
    int waiting = 0,
    int line = 0,
    int perSecond = 8000,
    int elsewhere = 0,
  }) {
    final end = ms + forMs;
    while (ms < end) {
      ms += 5;
      pool
        ..handedOut += perSecond * 5 ~/ 1000
        ..waiting = waiting;
      controller.sample(
        nowUs: ms * 1000,
        running: running,
        waiting: waiting + elsewhere,
        line: line,
        pools: pools,
      );
    }
    return controller.limit;
  }

  void start([ConcurrencyController? made, int size = 10]) {
    controller = made ?? ConcurrencyController();
    pools = [pool = PoolUse(size)];
    ms = 0;
    // The first reading opens the first window.
    read(forMs: 5);
  }

  /// A limit of 12, from a pool of 10.
  void close() {
    read(running: 400, waiting: 390);
    expect(controller.limit, 12);
  }

  setUp(start);

  group('the bounds', () {
    test('the limit starts open, between 4 and 65536', () {
      expect(open, 65536);
      expect(controller.limit, open);
      expect(controller.min, 4);
      expect(controller.max, open);
      expect(controller.decreases, 0);
      expect(ConcurrencyController(max: 8).limit, 8);
    });

    test('bounds that cannot hold are refused', () {
      expect(() => ConcurrencyController(min: 0), throwsArgumentError);
      expect(() => ConcurrencyController(min: 9, max: 8), throwsArgumentError);
      expect(ConcurrencyController(min: 1, max: 1).limit, 1);
    });
  });

  test('a pool that gives connections again refuses nobody whose turn comes '
      'soon, before the next reading as well', () {
    final use = PoolUse(2);
    for (var n = 0; n < 4; n++) {
      use.join();
    }
    // None is given: longer than the limit and the patience.
    var now = 0;
    for (; now <= 250000; now += 5000) {
      use.look(now, 30000);
    }
    expect(use.noneFreeForUs, isNotNull);
    void give() {
      use
        ..leave()
        ..moved();
    }

    give();
    use.look(now, 30000);
    expect(use.noneFreeForUs, isNotNull, reason: 'one of two, for three');
    give();
    expect(use.noneFreeForUs, isNull);
    // A long line is not served soon because two were given.
    for (var n = 0; n < 40; n++) {
      use.join();
    }
    expect(use.noneFreeForUs, isNotNull);
  });

  group('a busy pool with a queue', () {
    test('brings the limit to what uses its connections, and two', () {
      start(ConcurrencyController(min: 1));
      expect(read(running: 400, waiting: 390), 12);
      expect(controller.decreases, 1);
    });

    test('counts the handlers that wait for something else as at work', () {
      // 100 wait on a slow service, 10 hold connections, 290 wait for one.
      expect(read(running: 400, waiting: 290), 112);
    });

    test('counts a handler once that waited for a quiet pool and then '
        'worked', () {
      start(ConcurrencyController(max: 10), 2);
      final quiet = PoolUse(4);
      pools.add(quiet);
      quiet.waiting = 4;
      read(running: 10, waiting: 6, elsewhere: 4, forMs: 25);
      quiet.waiting = 0;
      expect(read(running: 10, waiting: 6, forMs: 25), 6);
    });

    test('never brings the limit below the pool and two: also when others '
        'hold its connections', () {
      expect(read(running: 16, waiting: 16), 12);
      expect(read(running: 12, waiting: 12), 12);
      expect(controller.decreases, 1);
    });

    test('is judged by the size of that pool', () {
      start(null, 4);
      expect(read(running: 16, waiting: 16), 6);
      start(null, 100);
      expect(read(running: 120, waiting: 20), 102);
    });

    test('says the same however often it is read: the handlers that are '
        'already in do not bring the limit down again', () {
      close();
      expect(read(running: 152, waiting: 142, forMs: 500), 12);
      expect(controller.decreases, 1);
    });

    test('comes down further when fewer are at work', () {
      expect(read(running: 400, waiting: 290), 112);
      expect(read(running: 112, waiting: 80), 34);
      expect(controller.decreases, 2);
    });

    test('a queue of two is what keeps its connections in use', () {
      read(running: 400, waiting: 2, forMs: 1000);
      expect(controller.limit, open);
      expect(read(running: 400, waiting: 3), 399);
    });

    test('a queue that was short for a moment is none', () {
      read(running: 16, waiting: 16, forMs: 40);
      read(running: 16, waiting: 2, forMs: 10);
      expect(controller.limit, open);
    });

    test('takes the moment with the most handlers at work', () {
      read(running: 400, waiting: 390, forMs: 20);
      read(running: 400, waiting: 350, forMs: 10);
      read(running: 400, waiting: 390, forMs: 20);
      expect(controller.limit, 52);
    });

    test('stays inside the bounds', () {
      start(ConcurrencyController(min: 14, max: 64));
      expect(read(running: 64, waiting: 60), 14);
      start(ConcurrencyController(max: 8));
      expect(read(running: 8, waiting: 8), 8);
      expect(controller.decreases, 0);
    });

    test('never raises the limit', () {
      close();
      expect(read(running: 300, waiting: 100), 12);
      expect(controller.decreases, 1);
    });
  });

  group('requests in line', () {
    test('come in, twice as many at once, when a connection was free for a '
        'moment', () {
      close();
      read(running: 12, waiting: 1, line: 300, forMs: 45);
      expect(read(running: 12, line: 300, forMs: 5), 24);
      expect(read(running: 24, line: 290), 48);
    });

    test('stay in line while the line was empty for a moment', () {
      close();
      read(running: 12, line: 5, forMs: 45);
      expect(read(running: 12, forMs: 5), 12);
    });

    test('all come in once no handler waited for the pool for a second, '
        'also when the line was empty for moments', () {
      close();
      read(running: 12, forMs: 900);
      expect(read(running: 12), 12, reason: '950 ms');
      expect(read(running: 12), open, reason: '1000 ms');
      close();
      read(running: 12, forMs: 900);
      expect(read(running: 12, line: 300), 24, reason: '950 ms');
      expect(read(running: 24, line: 300), open, reason: '1000 ms');
    });

    test('stay in line while the pool is full and quick', () {
      close();
      expect(read(running: 12, waiting: 1, line: 300, forMs: 2000), 12);
      expect(read(running: 12, waiting: 2, line: 300, forMs: 2000), 12);
    });

    test('stop at the upper bound', () {
      start(ConcurrencyController(max: 40));
      read(running: 40, waiting: 30);
      expect(controller.limit, 12);
      expect(read(running: 12, line: 30, forMs: 150), 40);
    });
  });

  group('a pool that hardly hands out connections', () {
    test('keeps nobody in line: its queue costs the worker nothing', () {
      read(running: 400, waiting: 390, perSecond: 200, forMs: 1000);
      expect(controller.limit, open);
      expect(controller.decreases, 0);
    });

    test('is none that is asked for 1000 a second or more, while its '
        'connections come back quickly: the worker is starting handlers', () {
      pool.asked += 100;
      expect(read(running: 400, waiting: 390, perSecond: 400), 12);
    });

    test('is one of slow queries, whatever is asked of it', () {
      pool.asked += 1000;
      expect(read(running: 400, waiting: 390, perSecond: 0), open);
      pool.asked += 1000;
      pool.handedOut += 4;
      expect(read(running: 400, waiting: 390, perSecond: 0), open);
    });

    test('is one that hands out fewer than 1000 a second', () {
      // The last reading of a window decides between 50 and 49.
      read(running: 400, waiting: 390, perSecond: 1000, forMs: 45);
      expect(read(running: 400, waiting: 390, perSecond: 800, forMs: 5), open);
      start();
      expect(read(running: 400, waiting: 390, perSecond: 1000), 12);
    });

    test('once busy, is one that hands out fewer than 500: a load near the '
        'threshold does not open and close the limit', () {
      close();
      // Over two windows: the first of these still counts the one before.
      expect(
        read(running: 12, waiting: 2, line: 100, perSecond: 600, forMs: 2000),
        12,
      );
      expect(controller.decreases, 1);
      read(running: 12, waiting: 2, line: 100, perSecond: 400, forMs: 100);
      expect(controller.limit, 24);
    });

    test('opens the limit a second after it last was busy with a queue', () {
      close();
      read(running: 12, waiting: 5, perSecond: 0, forMs: 1000);
      expect(read(running: 12, waiting: 5, line: 5, perSecond: 0), open);
    });

    test('is held again as soon as it is quick', () {
      read(running: 400, waiting: 390, perSecond: 200);
      expect(controller.limit, open);
      read(running: 400, waiting: 390);
      expect(controller.limit, 12);
    });
  });

  group('two pools', () {
    test('one that answers nobody is not held by one that is busy', () {
      // 40 wait for a pool whose connections never come back, 8 use the
      // busy one, which has a queue of 10.
      final stuck = PoolUse(4)..waiting = 40;
      pools.add(stuck);
      read(running: 58, waiting: 10, elsewhere: 40);
      expect(controller.limit, 50);
    });

    test('counts as at work the most that waited for the other', () {
      final stuck = PoolUse(4)..waiting = 40;
      pools.add(stuck);
      read(running: 58, waiting: 10, elsewhere: 40, forMs: 45);
      stuck.waiting = 1;
      expect(read(running: 19, waiting: 10, elsewhere: 1, forMs: 5), 50);
    });

    test('count a handler that waits for both once', () {
      // 34 handlers: 20 wait for both pools of 4, 4 use both, and 10 do
      // something else.
      start(null, 4);
      final other = PoolUse(4);
      pools.add(other);
      for (var n = 0; n < 10; n++) {
        other
          ..waiting = 20
          ..handedOut += 40;
        read(running: 34, waiting: 20, forMs: 5);
      }
      expect(controller.limit, 16);
    });

    test('that are both busy leave room for both', () {
      final other = PoolUse(20);
      pools.add(other);
      for (var n = 0; n < 10; n++) {
        other
          ..waiting = 50
          ..handedOut += 40;
        read(running: 100, waiting: 20, elsewhere: 50, forMs: 5);
      }
      expect(controller.limit, 32);
    });

    test('never bring it below the larger one that has a queue', () {
      final other = PoolUse(20);
      for (final both in [
        [pool, other],
        [other, pool],
      ]) {
        controller.reset();
        pools = both;
        read(forMs: 5);
        for (var n = 0; n < 10; n++) {
          other
            ..waiting = 50
            ..handedOut += 40;
          read(running: 70, waiting: 20, elsewhere: 50, forMs: 5);
        }
        expect(controller.limit, 22);
      }
    });

    test('one whose driver says that it has no connections is asked and '
        'gives none: that is no busy pool', () {
      final none = PoolUse(0);
      pools.add(none);
      for (var n = 0; n < 100; n++) {
        none
          ..waiting = 50
          ..asked += 100;
        expect(read(running: 60, perSecond: 0, elsewhere: 50, forMs: 5), open);
      }
    });

    test('a pool first used within a window had no queue before', () {
      read(running: 100, perSecond: 0, forMs: 25);
      pools.add(
        PoolUse(10)
          ..waiting = 80
          ..handedOut = 150,
      );
      expect(read(running: 100, perSecond: 0, elsewhere: 80, forMs: 25), open);
      pools.last.handedOut += 300;
      expect(read(running: 100, perSecond: 0, elsewhere: 80), 22);
    });
  });

  group('a window', () {
    test('is 50 ms', () {
      read(running: 400, waiting: 390, forMs: 45);
      expect(controller.limit, open);
      expect(read(running: 400, waiting: 390, forMs: 5), 12);
    });

    test('has three readings or more, however late the timer runs', () {
      int late(int atMs) {
        pool
          ..waiting = 390
          ..handedOut += 1000;
        return controller.sample(
          nowUs: atMs * 1000,
          running: 400,
          waiting: 390,
          line: 0,
          pools: pools,
        );
      }

      expect(late(100), open);
      expect(late(200), open);
      expect(late(300), 12);
    });

    test('counts what the pool handed out in the one before it as well', () {
      close();
      // None in this window, 400 in the one before: 4000 a second.
      expect(read(running: 12, waiting: 2, line: 9, perSecond: 0), 12);
      expect(read(running: 12, waiting: 2, line: 9, perSecond: 0), 24);
    });
  });

  group('the wait for a connection without the limit', () {
    /// 4000 requests that a pool of 8000 a second would keep waiting for
    /// half a second.
    void crowd({int forMs = 50, int line = 3998}) =>
        read(running: 12, waiting: 2, line: line, forMs: forMs);

    test('is what everybody who waits needs of the pool', () {
      close();
      crowd(line: 388, forMs: 100);
      expect(controller.poolWaitUs, 390 * 1000000 ~/ 8000);
      crowd(forMs: 100);
      expect(controller.poolWaitUs, 500000);
    });

    test('is the shorter of the last two windows', () {
      close();
      crowd(line: 78, forMs: 100);
      expect(controller.poolWaitUs, 10000);
      crowd();
      expect(controller.poolWaitUs, 10000, reason: 'a burst');
      crowd();
      expect(controller.poolWaitUs, 500000);
      crowd(line: 78);
      expect(controller.poolWaitUs, 10000);
    });

    test('counts the fewest who waited in a window', () {
      close();
      crowd(forMs: 100);
      crowd(forMs: 25);
      crowd(line: 78, forMs: 5);
      crowd(forMs: 20);
      expect(controller.poolWaitUs, 10000);
      crowd();
      read(running: 12, waiting: 0, line: 3998, forMs: 5);
      crowd(forMs: 45);
      expect(controller.poolWaitUs, 3998 * 125);
    });

    test('is none without a limit, which the handlers measure '
        'themselves', () {
      expect(controller.poolWaitUs, 0);
      read(running: 2, waiting: 2, forMs: 200);
      expect(controller.limit, open);
      expect(controller.poolWaitUs, 0);
    });

    test('is none once the pool is not busy: nobody knows how long a '
        'database that answers nobody will take', () {
      close();
      crowd(forMs: 100);
      read(running: 12, waiting: 12, line: 3998, perSecond: 0, forMs: 100);
      expect(controller.limit, 24);
      expect(controller.poolWaitUs, 0);
    });

    test('is that of the quicker of two busy pools, as the shortest wait '
        'of a query counts', () {
      final other = PoolUse(10);
      pools.add(other);
      close();
      for (var n = 0; n < 20; n++) {
        other
          ..handedOut += 80
          ..waiting = 0;
        read(running: 12, waiting: 2, line: 3998, forMs: 5);
      }
      expect(controller.poolWaitUs, 3998 * 1000000 ~/ 16000);
    });

    test('is none after a reset', () {
      close();
      crowd(forMs: 100);
      controller.reset();
      expect(controller.poolWaitUs, 0);
      read(running: 400, waiting: 390, forMs: 55);
      expect(controller.limit, 12);
      expect(controller.poolWaitUs, 0, reason: 'one window');
    });
  });

  test('reset opens the limit and forgets what was read', () {
    close();
    read(running: 12, waiting: 5, forMs: 45);
    expect(controller.reset(), open);
    expect(controller.limit, open);
    pools = [pool = PoolUse(10)];
    // The first reading opens a window again, however much was handed out
    // before it, and the next 50 ms are that window.
    pool.handedOut = 1000000;
    read(running: 400, waiting: 390, forMs: 5, perSecond: 0);
    read(running: 400, waiting: 390, forMs: 50, perSecond: 0);
    expect(controller.limit, open);
    expect(controller.decreases, 1, reason: 'counted since the start');
    expect(read(running: 400, waiting: 390, perSecond: 8000), 12);
    controller.reset();
    read(running: 400, waiting: 390, forMs: 5);
    read(running: 400, waiting: 390, forMs: 45);
    expect(controller.limit, open);
    expect(read(running: 400, waiting: 390, forMs: 5), 12);
  });

  test('a pool is idle once no handler at work has used it, and none has '
      'asked it for two windows', () {
    pool
      ..users = 1
      ..asked = 1;
    expect(pool.isIdle(0), isFalse);
    expect(pool.isIdle(5000000), isFalse, reason: 'its handler is at work');
    pool.users = 0;
    expect(pool.isIdle(5005000), isFalse);
    expect(pool.isIdle(5099000), isFalse);
    expect(pool.isIdle(5100000), isTrue);
    pool.asked++;
    expect(pool.isIdle(5105000), isFalse);
  });
}
