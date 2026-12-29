import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `ProcessSupervisor.stop()` while a child's `Process.start` has not
/// returned yet: that child is stopped too, `done` waits for it, and
/// `start()` spawns no further child. The children are fakes whose start
/// the test releases, so the order is fixed, not timed.
void main() {
  /// The signal `stop()` sends first.
  final graceful = Platform.isWindows
      ? ProcessSignal.sigkill
      : ProcessSignal.sigterm;

  /// A supervisor of [processes] fakes: [starts] receives each start, which
  /// returns once the test completes its completer.
  ProcessSupervisor supervisor(
    int processes,
    List<(int, Completer<Process>)> starts, {
    // Long enough that the kill after the timeout never ends a test.
    Duration shutdownTimeout = const Duration(minutes: 5),
    Duration readyTimeout = const Duration(minutes: 5),
    bool handleSignals = false,
    bool reportForcedStop = false,
  }) => ProcessSupervisor(
    executable: 'unused',
    arguments: const [],
    // Nothing listens on ports 1 and 2: a fake child is never ready.
    options: ServeOptions(
      host: '127.0.0.1',
      port: 1,
      shutdownTimeout: shutdownTimeout,
      readyTimeout: readyTimeout,
      reportForcedStop: reportForcedStop,
    ),
    processes: processes,
    logger: Logger(minimumLevel: .error),
    handleSignals: handleSignals,
    startProcess: (executable, arguments, {workingDirectory, environment}) {
      final started = Completer<Process>();
      starts.add((int.parse(environment!['DARAVEL_PROCESS_INDEX']!), started));
      return started.future;
    },
  );

  /// Waits for the first of [starts], which comes after a look at the ports.
  Future<void> firstStart(List<(int, Completer<Process>)> starts) async {
    final watch = Stopwatch()..start();
    while (starts.isEmpty && watch.elapsed < const Duration(seconds: 30)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  group('stop() while a child is starting', () {
    for (final firstExitsAtOnce in [true, false]) {
      test(
        'stops the late child and waits for it'
        '${firstExitsAtOnce ? '' : ', another child still stopping'}',
        () async {
          final starts = <(int, Completer<Process>)>[];
          final manager = supervisor(2, starts);
          final first = _FakeChild(101, exitOnSignal: firstExitsAtOnce);
          final late = _FakeChild(102);
          // start() fails once stop() runs: no child becomes ready.
          Object? startError;
          final starting = manager.start().then<void>(
            (_) {},
            onError: (Object error) => startError = error,
          );
          await firstStart(starts);
          expect(starts.map((s) => s.$1), [0]);
          starts[0].$2.complete(first);
          await pumpEventQueue();
          expect(starts.map((s) => s.$1), [0, 1]);

          var stopped = false;
          final stopping = manager.stop().then((_) => stopped = true);
          await pumpEventQueue();
          expect(first.signals, [graceful]);
          expect(
            stopped,
            isFalse,
            reason: 'stop() returned while child 1 was still starting',
          );

          starts[1].$2.complete(late);
          await pumpEventQueue();
          expect(late.signals, [
            graceful,
          ], reason: 'the child started during stop() is asked to stop');
          if (!firstExitsAtOnce) {
            expect(stopped, isFalse, reason: 'child 0 has not exited yet');
            first.exit();
          }
          await stopping.timeout(const Duration(seconds: 10));
          expect(first.exited && late.exited, isTrue);
          await starting.timeout(const Duration(seconds: 10));
          expect(startError, isStateError);
          expect(starts, hasLength(2));
        },
      );
    }

    for (final (code, report, expected, what) in [
      (1, true, 1, 'whose worker crashed'),
      (0, true, 0, 'that ended well'),
      (12, true, 0, 'that ended for its memory'),
      (13, false, 13, 'that cut requests off, and was asked to say so'),
      (-9, false, 0, 'that something killed'),
      (-9, true, 13, 'that something killed, as the system out of memory'),
      // How the stop itself ends a child at once: always on Windows, and
      // elsewhere one that has not begun to hear signals, nor to serve.
      (
        Platform.isWindows ? -1 : -15,
        true,
        0,
        'that the signal of the stop ended at once',
      ),
    ]) {
      test('a child $what in the stop: exit code $expected with '
          'reportForcedStop: $report', () async {
        final starts = <(int, Completer<Process>)>[];
        final manager = supervisor(1, starts, reportForcedStop: report);
        final child = _FakeChild(301, exitOnSignal: false);
        final starting = manager.start().then<void>((_) {}, onError: (_) {});
        await firstStart(starts);
        starts.single.$2.complete(child);
        await pumpEventQueue();
        final stopping = manager.stop();
        await pumpEventQueue();
        child.exit(code);
        await stopping.timeout(const Duration(seconds: 10));
        await starting.timeout(const Duration(seconds: 10));
        expect(manager.exitCode, expected);
      });
    }

    for (final (report, expected) in [(true, 13), (false, 0)]) {
      test('a child that has to be killed for the time of the stop is over: '
          'exit code $expected with reportForcedStop: $report', () async {
        final starts = <(int, Completer<Process>)>[];
        final manager = supervisor(
          1,
          starts,
          shutdownTimeout: Duration.zero,
          reportForcedStop: report,
        );
        final child = _FakeChild(302, exitOnSignal: false);
        final starting = manager.start().then<void>((_) {}, onError: (_) {});
        await firstStart(starts);
        starts.single.$2.complete(child);
        await pumpEventQueue();
        await manager.stop();
        expect(child.signals.last, ProcessSignal.sigkill);
        expect(manager.exitCode, expected);
        child.exit(-9);
        await starting.timeout(const Duration(seconds: 10));
      });
    }

    test('start() spawns no further child once stop() ran', () async {
      final starts = <(int, Completer<Process>)>[];
      final manager = supervisor(3, starts);
      Object? startError;
      final starting = manager.start().then<void>(
        (_) {},
        onError: (Object error) => startError = error,
      );
      await firstStart(starts);
      starts[0].$2.complete(_FakeChild(201));
      await pumpEventQueue();
      expect(starts.map((s) => s.$1), [0, 1]);

      final stopping = manager.stop();
      starts[1].$2.complete(_FakeChild(202));
      await pumpEventQueue();
      // A start made after stop() (none, once fixed) returns too, so
      // start() does not hang if the check below fails.
      for (final (_, started) in starts.skip(2)) {
        started.complete(_FakeChild(203));
      }
      await pumpEventQueue();
      expect(starts.map((s) => s.$1), [
        0,
        1,
      ], reason: 'child 2 was started after stop()');
      await stopping.timeout(const Duration(seconds: 10));
      await starting.timeout(const Duration(seconds: 10));
      expect(startError, isStateError);
    });

    test('stop() during the first start waits for that child', () async {
      final starts = <(int, Completer<Process>)>[];
      final manager = supervisor(2, starts);
      final only = _FakeChild(301);
      Object? startError;
      final starting = manager.start().then<void>(
        (_) {},
        onError: (Object error) => startError = error,
      );
      await firstStart(starts);
      expect(starts.map((s) => s.$1), [0]);

      var stopped = false;
      final stopping = manager.stop().then((_) => stopped = true);
      await pumpEventQueue();
      expect(
        stopped,
        isFalse,
        reason: 'stop() returned while child 0 was still starting',
      );
      starts[0].$2.complete(only);
      await stopping.timeout(const Duration(seconds: 10));
      expect(only.signals, [graceful]);
      expect(only.exited, isTrue);
      await starting.timeout(const Duration(seconds: 10));
      expect(startError, isStateError);
      expect(starts, hasLength(1));
    });

    test('a start that fails during stop() does not hold it', () async {
      final starts = <(int, Completer<Process>)>[];
      final manager = supervisor(2, starts);
      Object? startError;
      final starting = manager.start().then<void>(
        (_) {},
        onError: (Object error) => startError = error,
      );
      await firstStart(starts);
      final stopping = manager.stop();
      starts[0].$2.completeError(const ProcessException('unused', []));
      await stopping.timeout(const Duration(seconds: 10));
      await starting.timeout(const Duration(seconds: 10));
      expect(startError, isA<ProcessException>());
      expect(starts, hasLength(1));
    });

    test('run() fails only once the late child has exited', () async {
      final starts = <(int, Completer<Process>)>[];
      final manager = supervisor(2, starts);
      final first = _FakeChild(401);
      final late = _FakeChild(402, exitOnSignal: false);
      Object? runError;
      var ran = false;
      final running = manager.run().then<void>(
        (_) => ran = true,
        onError: (Object error) {
          ran = true;
          runError = error;
        },
      );
      await firstStart(starts);
      starts[0].$2.complete(first);
      await pumpEventQueue();
      expect(starts.map((s) => s.$1), [0, 1]);

      final stopping = manager.stop();
      starts[1].$2.complete(late);
      await pumpEventQueue();
      expect(late.signals, [graceful]);
      expect(
        ran,
        isFalse,
        reason: 'run() ended while the child started during stop() ran on',
      );
      late.exit();
      await stopping.timeout(const Duration(seconds: 10));
      await running.timeout(const Duration(seconds: 10));
      expect(runError, isStateError);
    });

    test('a child started after the shutdown timeout is killed', () async {
      final starts = <(int, Completer<Process>)>[];
      final manager = supervisor(2, starts, shutdownTimeout: Duration.zero);
      final late = _FakeChild(501);
      Object? startError;
      final starting = manager.start().then<void>(
        (_) {},
        onError: (Object error) => startError = error,
      );
      await firstStart(starts);
      expect(starts.map((s) => s.$1), [0]);
      // Nothing to wait for but the start: stop() gives up after the
      // timeout and its two extra seconds.
      await manager.stop().timeout(const Duration(seconds: 10));
      starts[0].$2.complete(late);
      await pumpEventQueue();
      expect(late.signals, [ProcessSignal.sigkill]);
      await starting.timeout(const Duration(seconds: 10));
      expect(startError, isStateError);
    });

    test('a child started while stop() drops the signal handlers gets one '
        'signal', () async {
      final starts = <(int, Completer<Process>)>[];
      final manager = supervisor(2, starts, handleSignals: true);
      final first = _FakeChild(601);
      final late = _FakeChild(602, exitOnSignal: false);
      Object? startError;
      final starting = manager.start().then<void>(
        (_) {},
        onError: (Object error) => startError = error,
      );
      await firstStart(starts);
      starts[0].$2.complete(first);
      await pumpEventQueue();
      expect(starts.map((s) => s.$1), [0, 1]);

      // stop() runs up to its first await before the start returns.
      final stopping = manager.stop();
      starts[1].$2.complete(late);
      await pumpEventQueue();
      expect(late.signals, [graceful]);
      late.exit();
      await stopping.timeout(const Duration(seconds: 10));
      await starting.timeout(const Duration(seconds: 10));
      expect(startError, isStateError);
    });
  });

  test('run() stops the children when start() fails', () async {
    final starts = <(int, Completer<Process>)>[];
    final manager = supervisor(2, starts, readyTimeout: Duration.zero);
    final children = [_FakeChild(701), _FakeChild(702)];
    var doneCompleted = false;
    unawaited(manager.done.then((_) => doneCompleted = true));
    Object? runError;
    StackTrace? runStack;
    List<List<ProcessSignal>>? signalsAtFailure;
    bool? doneAtFailure;
    final running = manager.run().then<void>(
      (_) => fail('run() returned although no child became ready'),
      onError: (Object error, StackTrace stack) {
        runError = error;
        runStack = stack;
        signalsAtFailure = [for (final c in children) List.of(c.signals)];
        doneAtFailure = doneCompleted;
      },
    );
    for (var i = 0; i < children.length; i++) {
      await firstStart(starts);
      starts[i].$2.complete(children[i]);
    }
    await running.timeout(const Duration(seconds: 10));
    expect(runError, isA<TimeoutException>());
    expect(
      '$runError',
      allOf(
        contains('did not listen on port'),
        contains('within 0s. Set SERVER_READY_TIMEOUT'),
      ),
    );
    expect('$runStack', contains('_waitReady'));
    expect(signalsAtFailure, [
      [graceful],
      [graceful],
    ], reason: 'every child is asked to stop before run() fails');
    expect(doneAtFailure, isTrue, reason: 'done completes before run() fails');
  });

  test('run() fails at once when the first start throws', () async {
    final starts = <(int, Completer<Process>)>[];
    final manager = supervisor(2, starts);
    final running = manager.run();
    await firstStart(starts);
    starts[0].$2.completeError(const ProcessException('unused', []));
    // Nothing was started, so the stop has nothing to wait for: well
    // within the shutdown timeout of five minutes.
    await expectLater(
      running.timeout(const Duration(seconds: 5)),
      throwsA(isA<ProcessException>()),
    );
    expect(starts, hasLength(1));
  });

  test('a start() that fails leaves done to stop()', () async {
    final starts = <(int, Completer<Process>)>[];
    final manager = supervisor(2, starts);
    var doneCompleted = false;
    unawaited(manager.done.then((_) => doneCompleted = true));
    final starting = manager.start();
    await firstStart(starts);
    starts[0].$2.completeError(const ProcessException('unused', []));
    await expectLater(starting, throwsA(isA<ProcessException>()));
    await pumpEventQueue();
    expect(doneCompleted, isFalse, reason: 'nothing stopped the supervisor');
    await manager.stop().timeout(const Duration(seconds: 5));
    expect(doneCompleted, isTrue);
  });

  test('start() after stop() starts nothing', () async {
    final starts = <(int, Completer<Process>)>[];
    final manager = supervisor(2, starts, handleSignals: true);
    await manager.stop().timeout(const Duration(seconds: 5));
    await expectLater(
      manager.start(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('stopped before it started'),
        ),
      ),
    );
    expect(starts, isEmpty);
  });
}

/// A child that records the signals it gets and exits on the first one
/// (or when [exit] is called, without [exitOnSignal]).
final class _FakeChild implements Process {
  _FakeChild(this.pid, {this.exitOnSignal = true});

  @override
  final int pid;

  final bool exitOnSignal;

  final List<ProcessSignal> signals = <ProcessSignal>[];

  final Completer<int> _exit = Completer<int>();

  bool get exited => _exit.isCompleted;

  void exit([int code = 0]) {
    if (!_exit.isCompleted) {
      _exit.complete(code);
    }
  }

  @override
  Future<int> get exitCode => _exit.future;

  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  IOSink get stdin => throw UnsupportedError('no stdin in a fake child');

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    if (exitOnSignal) {
      exit();
    }
    return true;
  }
}
