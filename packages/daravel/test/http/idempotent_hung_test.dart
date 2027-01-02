import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/side_by_side.dart';

/// `RouteEntry.idempotent()` when the handler, or the store that is to keep
/// its answer, never ends: its key does not stay locked for ever. The locks
/// last 100 ms here, or 500, which `idempotent()` itself refuses, so the
/// middleware is named directly.
void main() => sideBySide('handlers and stores that hang', servings);

void servings(Cases cases) {
  final Cases(:test, :group) = cases;
  late Application app;
  late int runs;
  late MemoryHandler log;

  Future<void> boot(Duration timeout) async {
    runs = 0;
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=',
        })
        .withRouting(
          apiPrefix: '',
          api: (r) => r
              .post('/orders', (_) async {
                if (++runs == 1) {
                  await Completer<void>().future;
                }
                return Response.created({'order': runs});
              })
              .middleware(const [
                IdempotentMiddleware(lockFor: Duration(milliseconds: 100)),
              ])
              .timeout(timeout),
        )
        .create();
    await app.boot();
    log = await app.run(() async => Log.spy());
    addTearDown(app.shutdown);
  }

  Future<int> send() async => (await app.handle(
    Request.fake(
      method: 'POST',
      path: '/orders',
      json: const {'item': 'tea'},
      headers: {'accept': 'application/json', 'idempotency-key': 'key-1'},
    ),
  )).status;

  /// Runs [scene], which begins with a [boot]. A machine that holds this
  /// isolate up for longer than the lock lasts lets it expire: the middleware
  /// logs that, and a repeat may then run beside the handler, as it says. Such
  /// a scene proves nothing and is played again, five times at most: a lock
  /// that is never extended still fails. The repeat can take the expired lock
  /// before the first request has noticed: the line gets a second to come.
  /// The middleware logs nothing once the handler has ended: [lost] says then
  /// whether the lock was gone when it was to be extended.
  Future<void> whileLocked(
    Future<void> Function() scene, {
    bool Function()? lost,
  }) async {
    for (var left = 4; ; left--) {
      try {
        return await scene();
      } on TestFailure {
        bool expired() =>
            (lost?.call() ?? false) ||
            log.records.any(
              (record) => record.message.contains('request expired; a repeat'),
            );
        for (var turn = 0; turn < 50 && !expired(); turn++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        if (left == 0 || !expired()) {
          rethrow;
        }
        await app.shutdown();
      }
    }
  }

  test(
    'gives its key back after 30 times lockFor, and says so',
    () => whileLocked(() async {
      await boot(const Duration(seconds: 1));
      expect(await send(), 503, reason: 'the request timed out');
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(await send(), 409, reason: 'the handler still runs');
      await Future<void>.delayed(const Duration(milliseconds: 2800));
      expect(await send(), 201);
      expect(runs, 2);
      expect(
        log.records.map((record) => record.message),
        contains(contains('it has run for longer than 3 s')),
      );
    }),
  );

  test(
    'keeps it for as long as the request may take',
    () => whileLocked(() async {
      await boot(const Duration(seconds: 5));
      final first = send();
      await Future<void>.delayed(const Duration(milliseconds: 4200));
      expect(await send(), 409);
      expect(await first, 503);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(await send(), 201);
    }),
  );

  group('a store whose writes hang without an error', () {
    late _HangingStore store;
    void Function()? meanwhile;

    Future<void> boot(Duration lockFor) async {
      runs = 0;
      meanwhile = null;
      store = _HangingStore();
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=',
          })
          .withCacheStore('hanging', (_) => store)
          .withRouting(
            apiPrefix: '',
            api: (r) => r
                .post('/orders', (_) {
                  meanwhile?.call();
                  return Response.created({'order': ++runs});
                })
                .middleware([
                  IdempotentMiddleware(lockFor: lockFor, store: 'hanging'),
                ]),
          )
          .create();
      await app.boot();
      log = await app.run(() async => Log.spy());
      addTearDown(app.shutdown);
    }

    Future<(int, String, bool)> order() async {
      final response = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/orders',
          json: const {'item': 'tea'},
          headers: {'accept': 'application/json', 'idempotency-key': 'key-1'},
        ),
      );
      return (
        response.status,
        await response.bodyText(),
        response.headers.has('idempotency-replayed'),
      );
    }

    Iterable<String> errors() => [
      for (final record in log.records)
        if (record.level == LogLevel.error) record.message,
    ];

    for (final (name, ended) in [
      ('a new record', false),
      ('one in the place of an entry that ended meanwhile', true),
    ]) {
      test(
        '$name: the request gets its answer, the key stays taken, and the '
        'record is there once the store is back',
        () => whileLocked(() async {
          await boot(const Duration(milliseconds: 500));
          store
            ..ended = ended
            ..hangs = true;
          expect(await order().timeout(const Duration(seconds: 10)), (
            201,
            '{"order":1}',
            false,
          ));
          expect(errors(), [contains('could not be stored yet')]);
          // One more try hangs meanwhile.
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          expect((await order()).$1, 409);
          store.hangs = false;
          await Future<void>.delayed(const Duration(milliseconds: 2000));
          expect(await order(), (201, '{"order":1}', true));
          // The tries given up end at last: they change nothing.
          store.letGo();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(await order(), (201, '{"order":1}', true));
          expect(runs, 1);
        }, lost: () => store.lockLost),
      );
    }

    test('the answer of a request that ran meanwhile is not replaced by '
        'that of one that lost its lock', () async {
      await boot(const Duration(seconds: 2));
      // The record of the one that ran meanwhile.
      const newer = '{"f":"of the other","s":201,"h":{},"b":""}';
      meanwhile = () => store.overtaking = newer;
      expect(await order(), (201, '{"order":1}', false));
      expect(store.overtaking, isNull);
      expect(await store.get(store.overtakenKey!), newer);
    });

    test('an entry that is damaged by the end of the run stays: it is of a '
        'run too', () async {
      await boot(const Duration(seconds: 2));
      meanwhile = () => store.damaged = true;
      expect(await order(), (201, '{"order":1}', false));
      final (status, _, replayed) = await order();
      expect((status, replayed, runs), (409, true, 1));
      expect(errors(), isNot(contains(contains('could not be stored'))));
    });

    test(
      'for longer than the tries last: the log says so, a repeat runs, and '
      'a try of before does not take the place of its record',
      () => whileLocked(() async {
        await boot(const Duration(milliseconds: 100));
        store.hangs = true;
        expect(await order().timeout(const Duration(seconds: 10)), (
          201,
          '{"order":1}',
          false,
        ));
        // 30 times lockFor, the last try and the end of the lock.
        await Future<void>.delayed(const Duration(milliseconds: 4500));
        expect(errors().last, contains('a repeat of it runs again'));
        store.hangs = false;
        expect(await order(), (201, '{"order":2}', false));
        // Its entry has ended now: a try that went on would replace it.
        store
          ..ended = true
          ..letGo();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        store.ended = false;
        expect(await order(), (201, '{"order":2}', true));
      }, lost: () => store.lockLost),
    );
  });
}

/// A store whose writes of values hang while [hangs], until [letGo]: they
/// reach it then.
final class _HangingStore
    implements LockRefreshingCacheStore, StrictReadCacheStore {
  final MemoryStore _memory = MemoryStore();
  bool hangs = false;
  Completer<void> _held = Completer<void>();

  /// Whether each value reads as none, although `add` finds it, until the
  /// next [put].
  bool ended = false;

  /// Whether each value is there and cannot be read, until the next [put].
  bool damaged = false;

  /// What another request writes under the next key that `add` is asked for:
  /// `add` finds an entry there that ends before it is read, and this comes
  /// right after that read.
  String? overtaking;
  String? overtakenKey;

  /// Whether a lock was gone when it was to be extended.
  bool lockLost = false;

  void letGo() {
    _held.complete();
    _held = Completer<void>();
  }

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> getStrict(String key) async {
    if (overtaking case final newer? when key == overtakenKey) {
      overtaking = null;
      await _memory.put(key, newer);
      return null;
    }
    return damaged
        ? throw const DamagedCacheEntryException('in a test')
        : ended
        ? null
        : await _memory.get(key);
  }

  @override
  Future<Object?> get(String key) => getStrict(key);

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    if (ended || damaged) {
      return false;
    }
    if (overtaking != null) {
      overtakenKey = key;
      return false;
    }
    if (hangs) {
      await _held.future;
    }
    return await _memory.add(key, value, ttl: ttl);
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    if (hangs) {
      await _held.future;
    }
    ended = damaged = false;
    await _memory.put(key, value, ttl: ttl);
  }

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _memory.acquireLock(name, owner, ttl);

  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async {
    final extended = await _memory.refreshLock(name, owner, ttl);
    lockLost |= !extended;
    return extended;
  }

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _memory.releaseLock(name, owner);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
