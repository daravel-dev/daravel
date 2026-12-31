import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_reverb/daravel_reverb.dart';
import 'package:test/test.dart';

Future<Application> booted([LogLevel level = LogLevel.critical]) async {
  final app = Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
      .withLogLevel(level)
      .create();
  await app.boot();
  addTearDown(app.shutdown);
  return app;
}

/// Lets the watcher's polls run (a few milliseconds each).
Future<void> polls([int count = 10]) async {
  for (var i = 0; i < count; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late MemoryStore signals;

  setUp(() => signals = MemoryStore());

  Future<(Application, ReverbRestartWatcher)> watching() async {
    final app = await booted();
    final watcher = ReverbRestartWatcher(
      app,
      signals,
      poll: const Duration(milliseconds: 2),
      spread: Duration.zero,
    )..start();
    addTearDown(watcher.stop);
    return (app, watcher);
  }

  Future<void> request(Object value) => signals.put(reverbRestartKey, value);

  test('a request already there at the start, even "from the future", is '
      'not one', () async {
    // Another machine's clock, ahead of this one.
    await request(
      DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch,
    );
    final (app, watcher) = await watching();
    await polls();
    expect(app.restartRequested, isFalse);
    expect(watcher.watching, isTrue);
  });

  test('a changed value restarts once; the worker spawned again does not '
      'restart again', () async {
    await request(1);
    final (app, watcher) = await watching();
    await polls();
    expect(app.restartRequested, isFalse);

    // An earlier time than the one there: still a new request.
    await request(0);
    await polls();
    expect(app.restartRequested, isTrue);
    expect(watcher.watching, isFalse);

    final (respawned, again) = await watching();
    await polls();
    expect(respawned.restartRequested, isFalse);
    expect(again.watching, isTrue);
  });

  test('a key never set, then set, is a request', () async {
    final (app, _) = await watching();
    await polls();
    expect(app.restartRequested, isFalse);
    await request(DateTime.now().millisecondsSinceEpoch);
    await polls();
    expect(app.restartRequested, isTrue);
  });

  test('a store down at the start: the value already there is no request '
      'once it answers; a new one is', () async {
    await request(1);
    final flaky = _Flaky(signals, failures: 5);
    final app = await booted();
    final watcher = ReverbRestartWatcher(
      app,
      flaky,
      poll: const Duration(milliseconds: 2),
      spread: Duration.zero,
    )..start();
    addTearDown(watcher.stop);
    await polls();
    expect(flaky.failures, 0, reason: 'the store answers again');
    expect(app.restartRequested, isFalse);
    await request(2);
    await polls();
    expect(app.restartRequested, isTrue);
  });

  for (final (what, hangs) in [('the first', 0), ('a later', 3)]) {
    test('$what read that never ends is given up: a request after it is '
        'seen', () async {
      await request(1);
      final hanging = _Hanging(signals, at: hangs);
      final app = await booted();
      final watcher = ReverbRestartWatcher(
        app,
        hanging,
        poll: const Duration(milliseconds: 2),
        spread: Duration.zero,
      )..start();
      addTearDown(watcher.stop);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      bool late() => DateTime.now().isAfter(deadline);
      while (hanging.reads < hangs + 3 && !late()) {
        await polls(1);
      }
      expect(app.restartRequested, isFalse);
      await request(2);
      while (!app.restartRequested && !late()) {
        await polls(1);
      }
      expect(app.restartRequested, isTrue);
    });
  }

  test('a store that answers no read: three wait at most, one word in the '
      'log, and a request is seen once one of them ends', () async {
    await request(1);
    final hanging = _Hanging(signals, from: 1);
    final log = MemoryHandler();
    final app = await booted(LogLevel.warning);
    app.logger.addHandler(log);
    final watcher = ReverbRestartWatcher(
      app,
      hanging,
      poll: const Duration(milliseconds: 2),
      spread: Duration.zero,
    )..start();
    addTearDown(watcher.stop);
    // Each is given up after 20 ms.
    await polls(60);
    expect(hanging.waiting, hasLength(3));
    // One that ends makes place for one.
    hanging.waiting.removeAt(0).completeError(const SocketException('gone'));
    await polls(40);
    expect(hanging.waiting, hasLength(3));
    expect(log.matching(LogLevel.warning, 'reverb:restart'), hasLength(1));
    expect(app.restartRequested, isFalse);
    // The line is there again.
    await request(2);
    hanging.from = null;
    hanging.waiting.removeAt(0).complete(1);
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!app.restartRequested && DateTime.now().isBefore(deadline)) {
      await polls(1);
    }
    expect(app.restartRequested, isTrue);
  });

  test('a store that answered nothing from the start: three wait, '
      'too', () async {
    final hanging = _Hanging(signals, from: 0);
    final watcher = ReverbRestartWatcher(
      await booted(),
      hanging,
      poll: const Duration(milliseconds: 2),
      spread: Duration.zero,
    )..start();
    addTearDown(watcher.stop);
    await polls(60);
    expect(hanging.waiting, hasLength(3));
  });

  group('stop() during the spread wait', () {
    for (final withCallback in [false, true]) {
      test(
        withCallback
            ? 'with onRestart: not called, and the poll does not come back'
            : 'no restart, and the poll does not come back',
        () async {
          await request(1);
          final app = await booted();
          var called = 0;
          final watcher = ReverbRestartWatcher(
            app,
            signals,
            poll: const Duration(milliseconds: 2),
            spread: const Duration(milliseconds: 300),
            // Always 250 ms of the 300.
            random: _Fixed(250),
            onRestart: withCallback ? () async => called++ : null,
          )..start();
          addTearDown(watcher.stop);
          await polls();
          await request(2);
          // The request is seen and the wait (250 ms) begins: no polls
          // meanwhile, so the test cannot pass without it.
          await polls();
          expect(watcher.watching, isFalse, reason: 'the request was seen');
          watcher.stop();
          await Future<void>.delayed(const Duration(milliseconds: 400));
          expect(app.restartRequested, isFalse);
          expect(called, 0);
          expect(watcher.watching, isFalse);
          await polls();
          expect(watcher.watching, isFalse);
        },
      );
    }
  });
}

/// A [Random] whose [nextInt] is always [value] (below the bound).
final class _Fixed implements Random {
  _Fixed(this.value);

  final int value;

  @override
  int nextInt(int max) => value < max ? value : max - 1;

  @override
  double nextDouble() => 0;

  @override
  bool nextBool() => false;
}

/// [inner], whose first [failures] reads throw (a store down for a moment).
final class _Flaky implements CacheStore {
  _Flaky(this.inner, {required this.failures});

  final CacheStore inner;
  int failures;

  @override
  StateScope get scope => inner.scope;

  @override
  Future<Object?> get(String key) {
    if (failures > 0) {
      failures--;
      throw StateError('store down');
    }
    return inner.get(key);
  }

  @override
  Future<Map<String, Object?>> many(List<String> keys) => inner.many(keys);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      inner.put(key, value, ttl: ttl);

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) =>
      inner.putMany(values, ttl: ttl);

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      inner.add(key, value, ttl: ttl);

  @override
  Future<int> increment(String key, [int by = 1]) => inner.increment(key, by);

  @override
  Future<int> decrement(String key, [int by = 1]) => inner.decrement(key, by);

  @override
  Future<void> forever(String key, Object? value) => inner.forever(key, value);

  @override
  Future<bool> forget(String key) => inner.forget(key);

  @override
  Future<void> flush() => inner.flush();

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      inner.acquireLock(name, owner, ttl);

  @override
  Future<bool> releaseLock(String name, String owner) =>
      inner.releaseLock(name, owner);

  @override
  Future<void> forceReleaseLock(String name) => inner.forceReleaseLock(name);

  @override
  Future<String?> lockOwner(String name) => inner.lockOwner(name);
}

/// [inner], whose read number [at] (from 0), or each [from] a number on,
/// does not end.
final class _Hanging extends _Flaky {
  _Hanging(super.inner, {this.at, this.from}) : super(failures: 0);

  final int? at;
  int? from;
  int reads = 0;

  /// The reads that have not ended.
  final List<Completer<Object?>> waiting = [];

  @override
  Future<Object?> get(String key) {
    final read = reads++;
    if (read != at && (from == null || read < from!)) {
      return super.get(key);
    }
    waiting.add(Completer());
    return waiting.last.future;
  }
}
