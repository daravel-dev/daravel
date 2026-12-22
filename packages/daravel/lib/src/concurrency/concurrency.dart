import 'dart:async';
import 'dart:io' show stderr;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart' show internal;

import '../foundation/cancellation.dart';
import '../foundation/container.dart';
import '../foundation/processors.dart';
import '../http/request.dart';
import '../logging/logger.dart';
import 'compute_pool.dart';

/// What [Concurrency.sync] and [Concurrency.fake] do to a zone.
final class ConcurrencyFake {
  ConcurrencyFake._();

  /// Tasks given to `run`.
  int ran = 0;

  /// Tasks given to `defer`.
  int deferred = 0;

  /// Fails unless [expected] tasks ran while faked.
  void assertRanCount(int expected) {
    if (ran != expected) {
      throw StateError('Expected $expected concurrent tasks, ran $ran.');
    }
  }

  /// Fails unless [expected] tasks were deferred while faked.
  void assertDeferredCount(int expected) {
    if (deferred != expected) {
      throw StateError('Expected $expected deferred tasks, got $deferred.');
    }
  }
}

/// Laravel's `Concurrency` facade, on a pool of warm worker isolates.
///
/// A task runs in another isolate, with its own memory. Facades do not work
/// there, because the worker has no application: pass the values a task needs
/// and return a result. A closure sends everything it captures, and an async
/// function's closures capture its whole scope, so a `Request` or a socket in
/// scope fails with an `ArgumentError`. Build tasks in a small function or
/// from static ones.
///
/// ```dart
/// final [users, orders] = await Concurrency.run<int>([
///   () => countLines(userFile),
///   () => countLines(orderFile),
/// ]);
/// ```
abstract final class Concurrency {
  /// Workers per isolate: [usableProcessors], at most 4. With `serve --isolates=N` each has its own pool.
  static int get maxWorkers => _maxWorkers;

  /// Sets the most isolates `Concurrency.run` uses at once.
  static set maxWorkers(int value) {
    if (value < 1) {
      throw RangeError.range(value, 1, null, 'maxWorkers');
    }
    _maxWorkers = value;
  }

  static int _maxWorkers = math.min(usableProcessors, 4);

  /// The most tasks waiting for a busy worker, across every caller of this
  /// isolate; `null` (the default) sets no limit. Past it a task fails at
  /// once with a `StateError` (`ComputePoolSaturatedError`) instead of
  /// queueing behind the others.
  static int? get maxQueue => _maxQueue;

  static set maxQueue(int? value) {
    if (value != null && value < 0) {
      throw RangeError.range(value, 0, null, 'maxQueue');
    }
    _maxQueue = value;
  }

  static int? _maxQueue;

  static final ComputePool _pool = ComputePool(
    () => _maxWorkers,
    maxQueue: () => _maxQueue,
  );

  static final Object _zoneKey = Object();

  static ConcurrencyFake? get _fake =>
      Zone.current[_zoneKey] as ConcurrencyFake?;

  /// Runs [tasks] at once and returns their results in the same order. Every
  /// task runs; then the first failure, by position, is rethrown with its
  /// stack trace. A task past [timeout] fails with a `TimeoutException`; the
  /// timeout starts when the task is handed to the pool, so it includes the
  /// wait for a worker other callers keep busy. Without [concurrency] a call
  /// hands the pool at most [maxWorkers] tasks at a time. Under a
  /// `CancellationToken` that is cancelled, a task no worker has taken yet
  /// fails at once with `OperationCancelledException` and never starts; a
  /// running one is left to finish.
  static Future<List<T>> run<T>(
    List<FutureOr<T> Function()> tasks, {
    int? concurrency,
    Duration? timeout,
  }) => _runAll(
    tasks,
    concurrency,
    (task, token) => _pool.run<T>(task, timeout: timeout, token: token),
  );

  /// [run] for tasks whose result is binary: a PDF, a CSV, an image, a
  /// compressed body. A result of `IsolatePayload.transferThreshold` (32 KB)
  /// or more comes back as a `TransferableTypedData`, copied once in the
  /// worker and moved here without a second copy; a smaller one is copied
  /// as `run` copies it. Give text (JSON) to [run], whose `String` results
  /// the VM shares without copying. Serve a result with `Response.computed`.
  ///
  /// ```dart
  /// final [pdf] = await Concurrency.runBytes([() => renderInvoice(data)]);
  /// return Response.computed(pdf, contentType: 'application/pdf');
  /// ```
  ///
  /// Order, failures, [concurrency] and [timeout] are as in [run].
  static Future<List<Uint8List>> runBytes(
    List<FutureOr<Uint8List> Function()> tasks, {
    int? concurrency,
    Duration? timeout,
  }) => _runAll(
    tasks,
    concurrency,
    (task, token) => _pool.runBytes(task, timeout: timeout, token: token),
  );

  /// [runBytes] of one [task] that waits at most [queueTimeout] for a
  /// worker, the start of a new one included ([ComputePool.run] says what
  /// zero does): past it the pool drops the task, which then never runs,
  /// and the call fails with a [ComputePoolSaturatedError], as under a full
  /// queue. A task a worker has taken is not timed.
  @internal
  static Future<Uint8List> runBytesWithin(
    FutureOr<Uint8List> Function() task,
    Duration queueTimeout,
  ) async => (await _runAll(
    [task],
    1,
    (task, token) =>
        _pool.runBytes(task, queueTimeout: queueTimeout, token: token),
  )).single;

  static Future<List<T>> _runAll<T>(
    List<FutureOr<T> Function()> tasks,
    int? concurrency,
    Future<T> Function(FutureOr<T> Function() task, CancellationToken? token)
    runOne,
  ) async {
    if (concurrency != null && concurrency < 1) {
      throw RangeError.range(concurrency, 1, null, 'concurrency');
    }
    // The caller's token: a task not started when it is cancelled never
    // starts, here as on the workers.
    final token = CancellationToken.current;
    final fake = _fake;
    if (fake != null) {
      fake.ran += tasks.length;
      final results = <T>[];
      for (final task in tasks) {
        token?.throwIfCancelled();
        results.add(await task());
      }
      return results;
    }
    final results = List<Object?>.filled(tasks.length, null);
    final failures = <int, (Object, StackTrace)>{};
    var next = 0;

    Future<void> lane() async {
      while (next < tasks.length) {
        final index = next++;
        try {
          results[index] = await runOne(tasks[index], token);
        } catch (error, stackTrace) {
          failures[index] = (error, stackTrace);
        }
      }
    }

    await Future.wait([
      for (
        var i = 0;
        // More lanes than workers would only queue in the pool, where a
        // task's timeout already runs.
        i < math.min(concurrency ?? _maxWorkers, tasks.length);
        i++
      )
        lane(),
    ]);
    if (failures.isNotEmpty) {
      final first = failures.keys.reduce(math.min);
      final (error, stackTrace) = failures[first]!;
      Error.throwWithStackTrace(error, stackTrace);
    }
    return [for (final result in results) result as T];
  }

  /// Runs [tasks] on the workers after the response is sent, or soon outside
  /// a request. Failures are logged. For work that needs facades, use
  /// `Request.defer`, which stays in this isolate.
  static Future<void> defer(List<FutureOr<void> Function()> tasks) async {
    final fake = _fake;
    if (fake != null) {
      fake.deferred += tasks.length;
      for (final task in tasks) {
        await task();
      }
      return;
    }
    final container = Container.currentOrNull;
    final logger = container?.tryMake<Logger>();

    Future<void> send() async {
      await Future.wait([
        for (final task in tasks)
          _pool.run<void>(task).catchError((Object error, StackTrace stack) {
            if (logger == null) {
              stderr.writeln('Deferred task failed: $error');
            } else {
              logger.error(
                'Deferred task failed',
                error: error,
                stackTrace: stack,
              );
            }
          }),
      ]);
    }

    final request = container?.tryMake<Request>();
    if (request != null) {
      request.defer(send);
    } else {
      Timer.run(() => unawaited(send()));
    }
  }

  /// Runs [task] here when [payloadBytes] is below [threshold], where crossing
  /// to a worker costs more than it saves, and on a worker otherwise.
  static Future<R> runIfLarge<R>(
    int payloadBytes,
    FutureOr<R> Function() task, {
    int threshold = 65536,
  }) async {
    if (payloadBytes < threshold) {
      return task();
    }
    return (await run<R>([task])).single;
  }

  /// Laravel's `sync` driver: in [body], tasks run one by one in this isolate.
  /// `defer` runs them straight away, so a test can check the result.
  static Future<R> sync<R>(FutureOr<R> Function() body) async =>
      runZoned(() async => body(), zoneValues: {_zoneKey: ConcurrencyFake._()});

  /// [sync], and counts the tasks for [body] to assert on.
  static Future<R> fake<R>(FutureOr<R> Function(ConcurrencyFake fake) body) {
    final fake = ConcurrencyFake._();
    return runZoned(() async => body(fake), zoneValues: {_zoneKey: fake});
  }

  /// Stops the workers, whoever still uses them: the tasks they run fail.
  /// The next `run` starts again. An application's shutdown stops them only
  /// once no other booted application of the isolate uses them
  /// ([releaseApplication]).
  static Future<void> shutdown() => _pool.shutdown();

  /// The booted applications of this isolate, which share the workers.
  static int _applications = 0;

  /// An application that booted: the workers stay up until it, and every
  /// other application that booted, shut down ([releaseApplication]).
  @internal
  static void holdForApplication() => _applications++;

  /// An application that shuts down: the workers stop when no booted
  /// application is left, so one shutting down (a scheduled command's,
  /// ending beside a task of another one) never fails the tasks the others
  /// run. [held] says whether this application booted
  /// ([holdForApplication]); one that never did stops them only when no
  /// other holds them.
  @internal
  static Future<void> releaseApplication({required bool held}) async {
    if (held && _applications > 0) {
      _applications--;
    }
    if (_applications == 0) {
      await _pool.shutdown();
    }
  }
}
