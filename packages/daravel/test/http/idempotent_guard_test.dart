import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/lock_time.dart';

/// Courses of the model of `RouteEntry.idempotent()`
/// (`test_models/idempotent`) in which a run could lose what keeps a repeat
/// from running too, though its node lived and the store answered.
///
/// The locks last 100 ms, which `idempotent()` itself refuses, so the
/// middleware is named directly. They end by the frozen [Clock].
void main() {
  late Application app;
  late _Store store;
  late int runs;

  /// What the first handler waits for.
  late Completer<void> gate;

  setUp(() async {
    runs = 0;
    gate = Completer<void>();
    store = _Store();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
        })
        .withCacheStore('steps', (_) => store)
        .withRouting(
          apiPrefix: '',
          api: (r) => r
            ..post('/orders', (_) async {
                  final run = ++runs;
                  if (run == 1) {
                    await gate.future;
                  }
                  return Response.created({'order': run});
                })
                .middleware(const [
                  IdempotentMiddleware(
                    store: 'steps',
                    lockFor: Duration(milliseconds: 100),
                  ),
                ])
                .timeout(const Duration(milliseconds: 1800))
            ..post('/slow', (_) async {
              runs++;
              await gate.future;
              return Response.created({'order': runs});
            }).middleware(const [
              IdempotentMiddleware(
                store: 'steps',
                lockFor: Duration(seconds: 1),
              ),
            ]),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    addTearDown(Clock.restore);
    Clock.freeze();
  });

  Future<Response> send([String path = '/orders']) => app.handle(
    Request.fake(
      method: 'POST',
      path: path,
      json: const {'item': 'tea'},
      headers: {'accept': 'application/json', 'idempotency-key': 'key-1'},
    ),
  );

  /// [time] in which a repeat finds the key taken.
  Future<void> staysTaken(Duration time) => lockTime(
    time,
    each: (passed) async => expect(
      ((await send()).status, runs),
      (409, 1),
      reason: 'after $passed',
    ),
  );

  /// The next refreshes of the lock, once there are [count]: each waits for
  /// its answer, and the [Clock] does not move meanwhile.
  Future<List<Completer<bool>>> refreshesUnderWay(int count) async {
    final waiting = store.refreshes = [];
    while (waiting.length < count) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    store.refreshes = null;
    return waiting;
  }

  Future<void> givesTheFirstAnswer() async {
    final again = await send();
    expect(await again.bodyText(), '{"order":1}');
    expect(again.headers['idempotency-replayed'], 'true');
    expect(runs, 1);
  }

  test('while the answer waits for the store the key stays taken, however long '
      'the handler took', () async {
    final first = send();
    // The lock of a handler is extended for 3 s here, 30 times its time, and
    // the answer is tried for as long: each part ends well within them, also
    // on a machine that halts for a while, and both together do not.
    final since = Stopwatch()..start();
    while (since.elapsed < const Duration(milliseconds: 2200)) {
      await staysTaken(const Duration(milliseconds: 100));
    }
    // A full disk: it can be read, and the locks are elsewhere.
    store.refusesWrites = true;
    gate.complete();
    expect((await first).status, 503, reason: 'its time was over before');
    for (
      var repeats = 0;
      repeats < 3 || since.elapsed < const Duration(milliseconds: 3700);
      repeats++
    ) {
      await staysTaken(const Duration(milliseconds: 100));
    }
    store.refusesWrites = false;
    await lockTime(const Duration(milliseconds: 1500));
    await givesTheFirstAnswer();
  });

  test('so it does after a handler that ended when the lock was extended no '
      'more, and had not run out yet', () async {
    final first = send();
    for (final refresh in await refreshesUnderWay(1)) {
      refresh.complete(true);
    }
    // By the clock of the lock no time passes.
    await Future<void>.delayed(const Duration(milliseconds: 3200));
    store.refusesWrites = true;
    expect((await first).status, 503, reason: 'its time was over before');
    // Then its last tenth is left: it is extended at once, not a beat later.
    Clock.travel(const Duration(milliseconds: 90));
    gate.complete();
    await pumpEventQueue();
    Clock.travel(const Duration(milliseconds: 20));
    expect(((await send()).status, runs), (409, 1));
    await staysTaken(const Duration(milliseconds: 500));
    store.refusesWrites = false;
    await lockTime(const Duration(milliseconds: 1500));
    await givesTheFirstAnswer();
  });

  test('a late no to one turn of the extension does not end it, when a later '
      'turn has extended the lock', () async {
    final first = send();
    final [late, ...others] = await refreshesUnderWay(1);
    for (final other in others) {
      other.complete(true);
    }
    await staysTaken(const Duration(milliseconds: 300));
    // What the stores of the framework say of a yes that took as long as the
    // lock lasts.
    late.complete(false);
    await staysTaken(const Duration(milliseconds: 300));
    gate.complete();
    expect((await first).status, 201);
    await givesTheFirstAnswer();
  });

  test('a late no to one turn of the extension does not end it, when a later '
      'turn is still without an answer', () async {
    final first = send();
    final [late, ...others] = await refreshesUnderWay(2);
    late.complete(false);
    await pumpEventQueue();
    for (final other in others) {
      other.complete(true);
    }
    await staysTaken(const Duration(milliseconds: 300));
    gate.complete();
    expect((await first).status, 201);
    await givesTheFirstAnswer();
  });

  group('two late noes', () {
    Iterable<String> told(MemoryHandler log) => [
      for (final record in log.records)
        if (record.message.contains('expired')) record.message,
    ];

    test('in a row end the extension, and the log says so', () async {
      final log = await app.run(() async => Log.spy());
      final waiting = store.refreshes = [];
      final first = send();
      await store.asked(3);
      waiting[0].complete(false);
      await pumpEventQueue();
      expect(told(log), isEmpty);
      waiting[1].complete(false);
      await pumpEventQueue();
      expect(told(log), hasLength(1));
      final asked = waiting.length;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(waiting, hasLength(asked));
      gate.complete();
      expect((await first).status, 201);
    });

    for (final (order, yes) in [
      ([0, 1, 2], 'before the second'),
      ([1, 0, 2], 'before both'),
    ]) {
      test('do not, when a turn between them was told yes $yes', () async {
        final log = await app.run(() async => Log.spy());
        final waiting = store.refreshes = [];
        final first = send();
        await store.asked(4);
        for (final turn in order) {
          waiting[turn].complete(turn == 1);
          await pumpEventQueue();
        }
        await store.asked(waiting.length + 1);
        store.refreshes = null;
        for (final refresh in waiting.skip(3)) {
          refresh.complete(true);
        }
        await staysTaken(const Duration(milliseconds: 300));
        expect(told(log), isEmpty);
        gate.complete();
        expect((await first).status, 201);
      });
    }
  });

  test(
    'a server whose clock is ahead by less than two thirds of the time of the '
    'lock finds the key taken, and by more it runs beside, as the guide '
    'says',
    () async {
      final first = send('/slow');
      Future<int> sendAheadBy(Duration ahead) async {
        Clock.travel(ahead);
        try {
          return (await send('/slow')).status;
        } finally {
          Clock.travel(-ahead);
        }
      }

      // The store goes by the clock of who asks, as the database's does.
      await lockTime(
        const Duration(seconds: 1),
        each: (passed) async => expect(
          (await sendAheadBy(const Duration(milliseconds: 550)), runs),
          (409, 1),
          reason: 'after $passed',
        ),
      );
      final second = sendAheadBy(const Duration(milliseconds: 1100));
      await pumpEventQueue();
      expect(runs, 2);
      gate.complete();
      expect((await first).status, 201);
      expect(await second, 201);
    },
  );
}

/// A store that refuses to write a value, and answers a refresh of a lock when
/// the test says.
final class _Store implements LockRefreshingCacheStore, StrictReadCacheStore {
  final MemoryStore _memory = MemoryStore();
  bool refusesWrites = false;

  /// The refreshes that wait, when they do: for a no, or to be carried out.
  List<Completer<bool>>? refreshes;

  /// Returns once [count] refreshes wait.
  Future<void> asked(int count) async {
    while (refreshes!.length < count) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> getStrict(String key) => _memory.get(key);

  @override
  Future<Object?> get(String key) => _memory.get(key);

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async =>
      refusesWrites
      ? throw const FileSystemException('No space left on device')
      : await _memory.add(key, value, ttl: ttl);

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _memory.acquireLock(name, owner, ttl);

  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async {
    if (refreshes case final waiting?) {
      final answer = Completer<bool>();
      waiting.add(answer);
      if (!await answer.future) {
        return false;
      }
    }
    return _memory.refreshLock(name, owner, ttl);
  }

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _memory.releaseLock(name, owner);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
