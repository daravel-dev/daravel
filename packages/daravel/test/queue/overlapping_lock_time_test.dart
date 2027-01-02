import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Exclusive extends Job {
  const _Exclusive();
  @override
  String get jobName => 'exclusive';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

/// Takes the lock and does not say so, and is gone then.
final class _Unheard implements CacheStore {
  final MemoryStore _memory = MemoryStore();
  bool goesAway = false;

  @override
  StateScope get scope => StateScope.cluster;
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    final taken = await _memory.acquireLock(name, owner, ttl);
    return goesAway ? throw const SocketException('reset') : taken;
  }

  @override
  Future<bool> releaseLock(String name, String owner) async => goesAway
      ? throw const SocketException('refused')
      : await _memory.releaseLock(name, owner);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The ends of a `WithoutOverlapping` lock that its model shows
/// (`test_models/job_locks`, `Overlap`): each job has the lock of its own try,
/// and one that nobody gives back ends after `expiresAfter`.
void main() {
  late Application app;
  late _Unheard store;

  setUp(() async {
    Clock.fake(DateTime.utc(2027));
    store = _Unheard();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
          'QUEUE_UNIQUE_LOCK_STORE': 'locks',
        })
        .withCacheStore('locks', (_) => store)
        .create();
    await app.boot();
    addTearDown(() async {
      Clock.restore();
      await app.shutdown();
    });
  });

  /// A try of a job with the key: whether its handler, which takes until [ends],
  /// has begun. One that has not waits for another try.
  Future<bool> begins([Future<void>? ends]) async {
    var began = false;
    final ctx = JobContext(
      id: '1',
      attempt: 1,
      queue: 'default',
      connection: 'memory',
      payload: const {},
    );
    final end = app.run(
      () => const WithoutOverlapping('k', expiresAfter: Duration(minutes: 5))
          .handle(ctx, const _Exclusive(), () async {
            began = true;
            await ends;
          }),
    );
    if (ends == null) {
      await end;
      expect(ctx.released, !began);
    } else {
      unawaited(end);
      await pumpEventQueue();
    }
    return began;
  }

  test('a handler that outlived its lock leaves that of the next one '
      'alone', () async {
    final first = Completer<void>();
    final second = Completer<void>();
    expect(await begins(first.future), isTrue);
    Clock.travel(const Duration(minutes: 4, seconds: 59));
    expect(await begins(), isFalse);
    Clock.travel(const Duration(seconds: 2));
    expect(await begins(second.future), isTrue);
    first.complete();
    await pumpEventQueue();
    expect(await begins(), isFalse, reason: 'the second one is at work');
    second.complete();
    await pumpEventQueue();
    expect(await begins(), isTrue);
  });

  test('the lock of a worker that was killed ends by itself', () async {
    expect(await begins(Completer<void>().future), isTrue);
    expect(await begins(), isFalse);
    Clock.travel(const Duration(minutes: 5, seconds: 1));
    expect(await begins(), isTrue);
  });

  test('so does one whose answer was lost, when the store is gone then: no '
      'handler runs meanwhile', () async {
    store.goesAway = true;
    await expectLater(begins(), throwsA(isA<SocketException>()));
    store.goesAway = false;
    expect(await begins(), isFalse);
    Clock.travel(const Duration(minutes: 5, seconds: 1));
    expect(await begins(), isTrue);
  });
}
