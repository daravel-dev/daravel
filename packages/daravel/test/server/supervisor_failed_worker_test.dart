import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// A provider whose boot throws: the worker reports WorkerFailed and
/// exits on its own.
final class _FailsToBoot extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    throw StateError('the database is down');
  }
}

/// A provider whose boot throws after a second.
final class _FailsLate extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    // For the test: the worker runs its boot now.
    File(failingLateBooting).writeAsStringSync('booting');
    await Future<void>.delayed(const Duration(seconds: 1));
    throw StateError('the database went away');
  }
}

/// Written by [_FailsLate] as its boot begins (one path per process).
final String failingLateBooting =
    '${Directory.systemTemp.path}/daravel_fails_late_$pid';

/// Top-level factory: fails a second into its boot.
Application failingLateApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withProviders([_FailsLate()])
        .create();

/// Top-level factory: sendable to worker isolates.
Application failingApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withProviders([_FailsToBoot()])
        .create();

/// Fails in worker 1 only, the way [how] says; worker 0 (and the main
/// isolate) boot.
final class _Worker1Fails extends ServiceProvider {
  const _Worker1Fails(this.how);

  final String how;

  @override
  Future<void> boot(Container container) async {
    if (Isolate.current.debugName != 'daravel-worker-1') {
      return;
    }
    if (how == 'late exit') {
      // Long enough for worker 0 to be ready and the test to stop the
      // supervisor first.
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    if (how == 'exit' || how == 'late exit') {
      // Ends the isolate without a WorkerFailed (as an uncaught
      // asynchronous error does): only its exit tells the supervisor.
      Isolate.exit();
    }
    throw StateError('the database is down');
  }
}

/// Worker 1 reports WorkerFailed; worker 0 becomes ready.
Application worker1FailsApp() => _partlyFailing('throw');

/// Worker 1 exits before it is ready; worker 0 becomes ready.
Application worker1ExitsApp() => _partlyFailing('exit');

/// Worker 1 exits before it is ready, 2 s into its boot.
Application worker1ExitsLateApp() => _partlyFailing('late exit');

/// What the main isolate's application did: its timer, and whether it was
/// shut down (the workers' copies of these are their own).
Timer? probeTimer;
bool probeClosed = false;
int probeHookCalls = 0;

/// Starts a periodic timer in the main isolate (it would keep the process
/// running), which only the application's shutdown cancels.
final class _ProbeTimer extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    if (!'${Isolate.current.debugName}'.startsWith('daravel-worker')) {
      probeTimer = Timer.periodic(const Duration(seconds: 1), (_) {});
    }
  }
}

/// [worker1FailsApp] with a supervisor hook: serveWith keeps its main
/// isolate application for the hooks.
Application worker1FailsHookedApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': partlyFailingDb})
        .withLogLevel(LogLevel.critical)
        .withProviders([const _Worker1Fails('throw'), _ProbeTimer()])
        .withShutdown((_) async {
          probeTimer?.cancel();
          probeClosed = true;
        })
        .withSupervisorHook((app, supervisor) {
          probeHookCalls++;
          return null;
        })
        .create();

/// Whether the stop function of the late hook ran, and what ends that hook.
bool lateHookStopped = false;
Completer<void> lateHook = Completer<void>();

/// Its supervisor hook stops the server and goes on; the one after it is
/// counted.
Application hookThatWaitsApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': partlyFailingDb})
        .withLogLevel(LogLevel.critical)
        .withSupervisorHook((app, supervisor) async {
          unawaited(supervisor.stop());
          await lateHook.future;
          return () => lateHookStopped = true;
        })
        .withSupervisorHook((app, supervisor) {
          probeHookCalls++;
          return null;
        })
        .create();

/// Its supervisor hook ends with the server; the one after it is counted.
Application hookThatFollowsApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': partlyFailingDb})
        .withLogLevel(LogLevel.critical)
        .withSupervisorHook((app, supervisor) async {
          unawaited(supervisor.stop());
          await supervisor.done;
          return () => lateHookStopped = true;
        })
        .withSupervisorHook((app, supervisor) {
          probeHookCalls++;
          return null;
        })
        .create();

/// Where [worker1FailsBadShutdownApp] logs (a daily file).
final String badShutdownLogs =
    '${Directory.systemTemp.path}${Platform.pathSeparator}'
    'daravel_partly_failing_logs_$pid';

/// The main isolate application of [worker1FailsBadShutdownApp], kept by
/// its shutdown hook so the test can close its logger.
Application? badShutdownApp;

/// [worker1FailsHookedApp] whose shutdown hook throws, logging errors to
/// [badShutdownLogs].
Application worker1FailsBadShutdownApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': partlyFailingDb,
          'LOG_CHANNEL': 'daily',
          'LOG_PATH': badShutdownLogs,
        })
        .withLogLevel(LogLevel.error)
        .withProviders([const _Worker1Fails('throw'), _ProbeTimer()])
        .withShutdown((container) async {
          probeTimer?.cancel();
          if (!'${Isolate.current.debugName}'.startsWith('daravel-worker')) {
            badShutdownApp = container.make<Application>();
          }
          throw StateError('the shutdown hook fails');
        })
        .withSupervisorHook((app, supervisor) => null)
        .create();

/// A file database: serveWith refuses an in-memory one with several
/// isolates (each would get its own).
final String partlyFailingDb =
    '${Directory.systemTemp.path}${Platform.pathSeparator}'
    'daravel_partly_failing_$pid.sqlite';

Application _partlyFailing(String how) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': partlyFailingDb})
        .withLogLevel(LogLevel.critical)
        .withProviders([_Worker1Fails(how)])
        .create();

/// Nothing listens on [port] any more: the connection is refused, or a
/// socket the OS still had open is closed at once.
Future<void> expectNothingListens(int port) async {
  final Socket socket;
  try {
    socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
      timeout: const Duration(seconds: 5),
    );
  } on OSError {
    // No IOException: macOS says so of a connection that was reset.
    return;
  } on SocketException {
    return;
  }
  socket.destroy();
  fail('a worker still listens on port $port');
}

/// A worker that fails to boot is reported once: its readiness future
/// fails with the worker's error, and its own exit is not counted as a
/// second crash (which used to schedule a second respawn for the same
/// index). stop() afterwards has nothing to wait for.
void main() {
  test(
    'a worker that fails while the supervisor stops ends the stop',
    () async {
      final supervisor = Supervisor(
        failingLateApp,
        ServeOptions(
          host: '127.0.0.1',
          port: await freePort(),
          isolates: 1,
          handleSignals: false,
          shutdownTimeout: const Duration(seconds: 10),
          readyTimeout: const Duration(seconds: 30),
        ),
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      final booting = File(failingLateBooting);
      if (booting.existsSync()) {
        booting.deleteSync();
      }
      addTearDown(() {
        if (booting.existsSync()) {
          booting.deleteSync();
        }
      });
      Object? failure;
      final starting = supervisor.start().then<void>(
        (_) {},
        onError: (Object error) => failure = error,
      );
      // Booting: the failure comes a second later, after the stop.
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (!booting.existsSync()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('the worker did not boot');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final watch = Stopwatch()..start();
      await supervisor.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      await starting;
      expect(failure, isNotNull);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('a worker that fails to boot is reported once and forgotten', () async {
    final supervisor = Supervisor(
      failingApp,
      ServeOptions(
        host: '127.0.0.1',
        port: await freePort(),
        isolates: 1,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 10),
        readyTimeout: const Duration(seconds: 30),
      ),
      logger: Logger(minimumLevel: .critical),
    );
    await expectLater(
      supervisor.start(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(startsWith('Worker 0 failed:'), contains('database is down')),
        ),
      ),
    );
    // The worker's own exit arrives after the failure; it must not be a
    // crash to respawn, and nothing holds stop().
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final watch = Stopwatch()..start();
    await supervisor.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(supervisor.exitCode, 0);
    expect(supervisor.ports, isEmpty, reason: 'no second isolate for index 0');
  });
  group('a start that partly fails takes the ready workers down', () {
    tearDownAll(() {
      final db = File(partlyFailingDb);
      if (db.existsSync()) {
        db.deleteSync();
      }
    });

    Supervisor partlyFailing(ApplicationFactory factory, int port) =>
        Supervisor(
          factory,
          ServeOptions(
            host: '127.0.0.1',
            port: port,
            isolates: 2,
            handleSignals: false,
            shutdownTimeout: const Duration(seconds: 5),
            readyTimeout: const Duration(seconds: 30),
          ),
          logger: Logger(minimumLevel: .critical),
        );

    test('a hook that still waits when the server stops does not hold '
        'it', () async {
      probeHookCalls = 0;
      await Application.serveWith(
        hookThatWaitsApp,
        host: '127.0.0.1',
        port: await freePort(),
        isolates: 2,
      ).timeout(const Duration(seconds: 20));
      expect(probeHookCalls, 0);
      // What it starts later is stopped at once.
      lateHook.complete();
      await pumpEventQueue();
      expect(lateHookStopped, isTrue);
    });

    test('no hook runs after one that ends with the server', () async {
      probeHookCalls = 0;
      lateHookStopped = false;
      await Application.serveWith(
        hookThatFollowsApp,
        host: '127.0.0.1',
        port: await freePort(),
        isolates: 2,
      ).timeout(const Duration(seconds: 20));
      await pumpEventQueue();
      expect((probeHookCalls, lateHookStopped), (0, true));
    });

    test('a worker that fails to boot', () async {
      final port = await freePort();
      final supervisor = partlyFailing(worker1FailsApp, port);
      await expectLater(
        supervisor.start(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(startsWith('Worker 1 failed:'), contains('database is down')),
          ),
        ),
      );
      // Worker 0 was drained before start() threw: nothing is left to
      // wait for, and nothing serves on a closed coordinator.
      await supervisor.done.timeout(const Duration(seconds: 1));
      expect(supervisor.ports, isEmpty);
      await expectNothingListens(port);
      expect(supervisor.exitCode, 0);
    });

    test('a worker that exits before it is ready, at once rather than after '
        'the ready timeout', () async {
      final port = await freePort();
      final supervisor = partlyFailing(worker1ExitsApp, port);
      final watch = Stopwatch()..start();
      await expectLater(
        supervisor.start(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'Worker 1 exited before it was ready.',
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
      await supervisor.done.timeout(const Duration(seconds: 1));
      expect(supervisor.ports, isEmpty);
      await expectNothingListens(port);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('a stop during start does not wait the ready timeout for a worker '
        'that then exits before it is ready', () async {
      final port = await freePort();
      final supervisor = partlyFailing(worker1ExitsLateApp, port);
      final watch = Stopwatch()..start();
      final started = supervisor.start();
      // Worker 0 is ready, worker 1 still booting: stop (a signal would).
      while (supervisor.ports.isEmpty) {
        expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final stopped = supervisor.stop();
      await expectLater(
        started,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'Worker 1 exited before it was ready.',
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
      await stopped.timeout(const Duration(seconds: 1));
      await expectNothingListens(port);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('Application.serveWith fails, and nothing serves after it', () async {
      final port = await freePort();
      await expectLater(
        Application.serveWith(
          worker1FailsApp,
          host: '127.0.0.1',
          port: port,
          isolates: 2,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            startsWith('Worker 1 failed:'),
          ),
        ),
      );
      await expectNothingListens(port);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('Application.serveWith with supervisor hooks shuts its main '
        'isolate application down when the start fails', () async {
      final port = await freePort();
      probeTimer = null;
      probeClosed = false;
      probeHookCalls = 0;
      addTearDown(() => probeTimer?.cancel());
      await expectLater(
        Application.serveWith(
          worker1FailsHookedApp,
          host: '127.0.0.1',
          port: port,
          isolates: 2,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            startsWith('Worker 1 failed:'),
          ),
        ),
      );
      expect(probeHookCalls, 0, reason: 'no hook runs after a failed start');
      expect(probeClosed, isTrue, reason: 'its shutdown ran');
      expect(probeTimer?.isActive, isFalse, reason: 'its timer is cancelled');
      await expectNothingListens(port);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('Application.serveWith with supervisor hooks throws the start '
        'failure, not a failure of the shutdown after it', () async {
      final port = await freePort();
      probeTimer = null;
      addTearDown(() => probeTimer?.cancel());
      final logs = Directory(badShutdownLogs);
      badShutdownApp = null;
      addTearDown(() async {
        // What serveWith logs last can open the daily file again; Windows
        // refuses to delete an open file.
        await badShutdownApp?.logger.close();
        await deleteTempDirectory(logs);
      });
      await expectLater(
        Application.serveWith(
          worker1FailsBadShutdownApp,
          host: '127.0.0.1',
          port: port,
          isolates: 2,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            startsWith('Worker 1 failed:'),
          ),
        ),
      );
      expect(badShutdownApp, isNotNull, reason: 'its shutdown hook ran');
      // The daily file is written in the background.
      String logged() => !logs.existsSync()
          ? ''
          : [
              for (final file in logs.listSync().whereType<File>())
                file.readAsStringSync(),
            ].join();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      // Once by worker 1, whose boot failed, and once by this isolate.
      int lines() =>
          'releasing a withShutdown hook failed","error":'
                  '"Bad state: the shutdown hook fails'
              .allMatches(logged())
              .length;
      while (lines() < 2 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(lines(), 2);
      await expectNothingListens(port);
    }, timeout: const Timeout(Duration(minutes: 1)));
  });
}
