import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/concurrency/compute_pool.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// A task still waiting for a worker when its [CancellationToken] is
/// cancelled fails with [OperationCancelledException] and never starts
/// (#157); one already running is left alone.

/// Writes [started], then holds its worker until [gate] exists.
int startThenHold(String started, String gate) {
  File(started).writeAsStringSync('yes');
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!File(gate).existsSync()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Never released.');
    }
    sleep(const Duration(milliseconds: 5));
  }
  return 0;
}

/// Writes [path]: the task ran.
int mark(String path) {
  File(path).writeAsStringSync('ran');
  return 1;
}

Uint8List markBytes(String path) {
  File(path).writeAsStringSync('ran');
  return Uint8List(1);
}

// Tasks are built here, apart from the tests: a closure sends what its
// scope holds, and a test's scope holds the pool.
int Function() holding(String started, String gate) =>
    () => startThenHold(started, gate);
int Function() marking(String path) =>
    () => mark(path);
Uint8List Function() markingBytes(String path) =>
    () => markBytes(path);

Future<void> until(String path) async {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!File(path).existsSync()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('$path never appeared.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory dir;
  late String started;
  late String gate;
  late String ran;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_cancel_');
    started = '${dir.path}/started';
    gate = '${dir.path}/release';
    ran = '${dir.path}/ran';
  });
  tearDown(() => deleteTempDirectory(dir));

  void release() => File(gate).writeAsStringSync('go');

  Matcher cancelled([Object? reason]) => throwsA(
    isA<OperationCancelledException>().having(
      (e) => e.reason,
      'reason',
      reason,
    ),
  );

  group('ComputePool', () {
    test('a task waiting for a worker when its token is cancelled fails and '
        'never starts', () async {
      final pool = ComputePool(() => 1);
      addTearDown(pool.shutdown);
      final busy = pool.run(holding(started, gate));
      final token = CancellationToken();
      final queued = pool.run(marking(ran), token: token);
      final queuedBytes = pool.runBytes(markingBytes(ran), token: token);
      expect(pool.waiting, 2);
      final failed = [
        expectLater(queued, cancelled('stop')),
        expectLater(queuedBytes, cancelled('stop')),
      ];
      token.cancel('stop');
      // At once, while the worker is still held.
      expect(pool.waiting, 0);
      await Future.wait(failed);
      release();
      expect(await busy, 0);
      expect(File(ran).existsSync(), isFalse);
      // The worker went back to the pool.
      expect(await pool.run(() => 2), 2);
      expect(pool.size, 1);
    });

    test('a token cancelled before the call starts no worker', () async {
      final pool = ComputePool(() => 1);
      addTearDown(pool.shutdown);
      final token = CancellationToken()..cancel();
      await expectLater(pool.run(marking(ran), token: token), cancelled());
      expect(pool.size, 0);
      expect(File(ran).existsSync(), isFalse);
    });

    test('a cancel ends the wait for a worker that starts, which serves the '
        'next task', () async {
      final start = Completer<void>();
      final pool = ComputePool(() => 1, beforeSpawn: () => start.future);
      addTearDown(pool.shutdown);
      final token = CancellationToken();
      final starting = expectLater(
        pool.run(marking(ran), token: token),
        cancelled('stop'),
      );
      expect(token.listenerCount, 1);
      token.cancel('stop');
      await starting;
      start.complete();
      expect(await pool.run(() => 2), 2);
      expect(pool.size, 1);
      expect(File(ran).existsSync(), isFalse);
    });

    test('the token keeps no listener of a wait that ended', () async {
      final token = CancellationToken();
      var fail = true;
      final pool = ComputePool(
        () => 1,
        beforeSpawn: () {
          if (fail) {
            throw StateError('The worker exited at start.');
          }
        },
      );
      addTearDown(pool.shutdown);
      await expectLater(pool.run(() => 1, token: token), throwsStateError);
      expect(token.listenerCount, 0, reason: 'the start failed');
      fail = false;
      expect(await pool.run(() => 1, token: token), 1);
      expect(token.listenerCount, 0, reason: 'the worker started');

      final busy = pool.run(holding(started, gate));
      await expectLater(
        pool.run(
          () => 1,
          token: token,
          queueTimeout: const Duration(milliseconds: 1),
        ),
        throwsA(isA<ComputePoolSaturatedError>()),
      );
      expect(token.listenerCount, 0, reason: 'the wait ran out');
      final served = pool.run(() => 1, token: token);
      expect(token.listenerCount, 1);
      release();
      expect(await busy, 0);
      expect(await served, 1);
      expect(token.listenerCount, 0, reason: 'a worker came free');

      File(gate).deleteSync();
      final held = expectLater(
        pool.run(holding(started, gate)),
        throwsA(anything),
      );
      final stopped = expectLater(
        pool.run(() => 1, token: token),
        throwsStateError,
      );
      expect(token.listenerCount, 1);
      await pool.shutdown();
      await Future.wait([held, stopped]);
      expect(token.listenerCount, 0, reason: 'the pool was shut down');
    });

    test('a running task is left alone', () async {
      final pool = ComputePool(() => 1);
      addTearDown(pool.shutdown);
      final token = CancellationToken();
      final running = pool.run(holding(started, gate), token: token);
      await until(started);
      token.cancel();
      release();
      expect(await running, 0);
    });
  });

  test('a pool call given no token ignores the zone\'s: hashing keeps '
      'its own behaviour', () async {
    final pool = ComputePool(() => 1);
    addTearDown(pool.shutdown);
    final token = CancellationToken()..cancel();
    expect(await token.run(() => pool.run(marking(ran))), 1);
  });

  group('Concurrency.run', () {
    tearDown(Concurrency.shutdown);

    test('a task behind the others when the token is cancelled fails with '
        'OperationCancelledException and never starts; the running one '
        'finishes', () async {
      final token = CancellationToken();
      final all = token.run(
        () => Concurrency.run<int>([
          holding(started, gate),
          marking(ran),
        ], concurrency: 1),
      );
      await until(started);
      token.cancel('stop');
      release();
      await expectLater(all, cancelled('stop'));
      expect(File(ran).existsSync(), isFalse);
    });

    test('under sync, a task after the cancel does not run', () async {
      final token = CancellationToken();
      var second = false;
      await Concurrency.sync(() async {
        await expectLater(
          token.run(
            () => Concurrency.run<int>([
              () {
                token.cancel();
                return 1;
              },
              () {
                second = true;
                return 2;
              },
            ]),
          ),
          cancelled(),
        );
      });
      expect(second, isFalse);
    });
  });
}
