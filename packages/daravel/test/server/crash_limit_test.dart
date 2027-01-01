// A port that refuses takes two seconds to say so on Windows, and a test here
// asks for up to twenty.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/crash_window.dart';
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/side_by_side.dart';
import 'support/free_port.dart';

/// `maxCrashesPerMinute` means the same in both supervisors (#994): the
/// crash that reaches it stops the server with exit code 1, the ones before
/// it are started again. Each is driven to exactly that crash.
void main() => sideBySide(
  'the limit of the crashes',
  limit: const Duration(minutes: 3),
  limits,
);

void limits(Cases cases) {
  final Cases(:test, :group, :setUp) = cases;
  test('both supervisors have the same default', () {
    final isolates = Supervisor(crashingApp, const ServeOptions());
    final processes = ProcessSupervisor(
      executable: 'unused',
      arguments: const [],
      options: const ServeOptions(),
      processes: 1,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    expect(isolates.maxCrashesPerMinute, 5);
    expect(processes.maxCrashesPerMinute, isolates.maxCrashesPerMinute);
  });

  for (final limit in [1, 3]) {
    test(
      'Supervisor (isolates) stops at crash $limit of $limit',
      () => _expectStopsAt(limit, _Isolates.start),
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'ProcessSupervisor stops at crash $limit of $limit',
      () => _expectStopsAt(limit, _Processes.start),
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  group('the crashes of one minute', () {
    late Duration now;
    setUp(() => now = Duration.zero);
    CrashWindow window(int max) => CrashWindow(max, elapsed: () => now);
    Duration? crash(CrashWindow crashes, Duration at) {
      now = at;
      return crashes.add();
    }

    test('are restarted after 1, 2, 4 and 8 seconds; the fifth is not', () {
      final crashes = window(5);
      expect(
        [for (var i = 0; i < 5; i++) crash(crashes, Duration(seconds: i))],
        const [
          Duration(seconds: 1),
          Duration(seconds: 2),
          Duration(seconds: 4),
          Duration(seconds: 8),
          null,
        ],
      );
      expect(crashes.length, 5);
    });

    test('wait 32 seconds at most', () {
      final crashes = window(100);
      final waits = [
        for (var i = 0; i < 20; i++) crash(crashes, Duration(seconds: i)),
      ];
      expect(waits.skip(5), everyElement(const Duration(seconds: 32)));
    });

    test('wait for each start in a row that did not listen too, however far '
        'apart they are', () {
      final crashes = window(5);
      final waits = <int>[];
      for (var i = 0; i < 7; i++) {
        now = const Duration(minutes: 2) * i;
        waits.add(crashes.add(unready: i + 1)!.inSeconds);
      }
      expect(waits, [1, 2, 4, 8, 16, 32, 32]);
    });

    test('are forgotten a whole minute later, and by a clear', () {
      const minute = Duration(minutes: 1);
      const moment = Duration(milliseconds: 1);
      final crashes = window(2);
      expect(crash(crashes, Duration.zero), const Duration(seconds: 1));
      // A minute later to the moment: outside the minute.
      expect(crash(crashes, minute), const Duration(seconds: 1));
      crashes.clear();
      expect(crash(crashes, minute), const Duration(seconds: 1));
      expect(crash(crashes, minute * 2 - moment), isNull);
    });
  });

  group('ProcessSupervisor', () {
    late MemoryHandler log;
    late List<_FakeChild> children;
    late List<(Duration, _FakeTimer)> timers;

    /// Whether the executable is gone.
    late bool gone;
    late int free;
    late ServerSocket listener;

    /// How the first child of an index comes to listen. Not before it is
    /// started: what listens then is another program.
    late Future<void> Function(int index) listens;
    setUp(() async {
      log = MemoryHandler();
      children = [];
      timers = [];
      gone = false;
      free = await freePort();
      listens = (_) async {
        listener = await ServerSocket.bind('127.0.0.1', free);
        addTearDown(listener.close);
        listener.listen((socket) => socket.destroy());
      };
    });

    ProcessSupervisor supervisor({
      int processes = 1,
      int? port,
      Duration Function()? elapsed,
    }) {
      final made = ProcessSupervisor(
        executable: 'unused',
        arguments: const [],
        options: ServeOptions(host: '127.0.0.1', port: port ?? free),
        processes: processes,
        elapsed: elapsed,
        logger: Logger(handlers: [log]),
        handleSignals: false,
        startProcess:
            (executable, arguments, {workingDirectory, environment}) async {
              if (gone) {
                throw const ProcessException('unused', [], 'no such file');
              }
              final child = _FakeChild();
              children.add(child);
              if (children.length <= processes) {
                await listens(children.length - 1);
              }
              return child;
            },
      );
      addTearDown(made.stop);
      return made;
    }

    /// Runs [body] with the restarts' timers, those of whole seconds, in the
    /// test's hands.
    Future<void> withTimers(Future<void> Function() body) => runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration < const Duration(seconds: 1) ||
              duration.inSeconds > 16) {
            return parent.createTimer(zone, duration, callback);
          }
          final timer = _FakeTimer(() => zone.runGuarded(callback));
          timers.add((duration, timer));
          return timer;
        },
      ),
    );

    /// The delays of the restarts. The question whether a port is taken has a
    /// limit of a second too, a timer that its answer cancels.
    List<int> delays() => [
      for (final (duration, timer) in timers)
        if (!timer.cancelled) duration.inSeconds,
    ];

    /// How many crashes were told of; each is, once it is known what follows.
    int told() =>
        log.records.where((record) => record.level == LogLevel.error).length;

    /// Not by [delays]: a real connection asks for a port meanwhile, and its
    /// limit is one of them for as long as that takes.
    Future<void> until(bool Function() isSo) async {
      final watch = Stopwatch()..start();
      while (!isSo()) {
        if (watch.elapsed > const Duration(seconds: 20)) {
          fail('Nothing was told of the crash, and nothing started.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    /// The restart that waits is due: until its process is started, or the
    /// try has failed and the next one waits.
    Future<void> restart() async {
      final (started, before) = (children.length, told());
      timers.last.$2.fire();
      await until(() => children.length > started || told() > before);
      await pumpEventQueue();
    }

    test(
      'a restart that cannot start the program is a crash, tried again '
      'after a longer delay',
      () => withTimers(() async {
        final server = supervisor();
        await server.start();
        timers.clear();
        gone = true;
        await listener.close();
        await untilNobodyListens(free);
        children.single.exit(1);
        await until(() => told() > 0);
        expect(delays(), [1]);
        await restart();
        expect(delays(), [1, 2]);
        expect(server.exitCode, 0);
        // It is back: the third try starts it.
        gone = false;
        await restart();
        expect(children, hasLength(2));
        expect(delays(), [1, 2]);
        expect(log.hasLogged(LogLevel.error, 'could not be started'), isTrue);
      }),
    );

    test(
      'gives up on a program that never starts again',
      () => withTimers(() async {
        final server = supervisor();
        await server.start();
        timers.clear();
        gone = true;
        await listener.close();
        await untilNobodyListens(free);
        children.single.exit(1);
        await until(() => told() > 0);
        for (var i = 0; i < 4; i++) {
          await restart();
        }
        expect(delays(), [1, 2, 4, 8]);
        await server.done.timeout(const Duration(seconds: 5));
        expect(server.exitCode, 1);
      }),
    );

    group('starts that never come to listen, too far apart for a minute', () {
      late int port;
      late List<ServerSocket?> listeners;
      late Duration now;

      Future<void> listen(int index) async {
        final socket = await ServerSocket.bind('127.0.0.1', port + index);
        addTearDown(socket.close);
        socket.listen((socket) => socket.destroy());
        listeners[index] = socket;
      }

      /// Two processes that listen, on ports next to each other.
      Future<ProcessSupervisor> started() async {
        now = Duration.zero;
        listeners = List.filled(4, null);
        port = await freePort();
        listens = listen;
        final server = supervisor(processes: 2, port: port, elapsed: () => now);
        await server.start();
        timers.clear();
        return server;
      }

      Future<void> exits(int child, {int? closes}) async {
        if (closes != null) {
          await listeners[closes]!.close();
        }
        now += const Duration(minutes: 1);
        final before = told();
        children[child].exit(1);
        await until(() => told() > before);
      }

      /// The process whose restart waits is started, and exits in its boot.
      Future<void> startsInVain() async {
        await restart();
        await exits(children.length - 1);
      }

      test(
        'end the server at the fifth while none serves',
        () => withTimers(() async {
          final server = await started();
          await exits(1, closes: 1);
          // Four while the other served count no more once that one exits.
          for (var i = 0; i < 4; i++) {
            await startsInVain();
          }
          await exits(0, closes: 0);
          for (var i = 0; i < 4; i++) {
            expect(server.exitCode, 0, reason: 'start $i');
            await startsInVain();
          }
          expect(server.exitCode, 0);
          await startsInVain();
          await server.done.timeout(const Duration(seconds: 5));
          expect(server.exitCode, 1);
          expect(
            log.hasLogged(
              LogLevel.error,
              'Crash loop: 5 starts in a row did not come to listen; stopping',
            ),
            isTrue,
          );
        }),
      );

      test(
        'do not while another process serves',
        () => withTimers(() async {
          final server = await started();
          await exits(1, closes: 1);
          for (var i = 0; i < 5; i++) {
            await startsInVain();
          }
          expect(server.exitCode, 0);
          expect(
            log.hasLogged(LogLevel.error, 'process 0 serves on, trying again'),
            isTrue,
          );
        }),
      );

      test(
        'count from the last that listened',
        () => withTimers(() async {
          final server = await started();
          await exits(1, closes: 1);
          await exits(0, closes: 0);
          for (var i = 0; i < 4; i++) {
            await startsInVain();
          }
          await restart();
          await listen(0);
          // Until it is seen: the question before has half a second for its
          // answer, and Windows takes longer to refuse.
          for (var i = 0; i < 3; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 500));
          }
          // Process 1, whose restart has waited since the beginning.
          final before = children.length;
          timers.firstWhere((timer) => !timer.$2.cancelled).$2.fire();
          await until(() => children.length > before);
          await pumpEventQueue();
          await exits(children.length - 1);
          expect(log.hasLogged(LogLevel.error, 'Crash loop'), isFalse);
          expect(server.exitCode, 0);
        }),
      );

      test(
        'are also those of a program that is gone',
        () => withTimers(() async {
          final server = await started();
          await exits(1, closes: 1);
          await exits(0, closes: 0);
          gone = true;
          for (var i = 0; i < 5; i++) {
            now += const Duration(minutes: 1);
            await restart();
          }
          await server.done.timeout(const Duration(seconds: 5));
          expect(server.exitCode, 1);
        }),
      );

      test(
        'do not while a swap starts processes that may serve',
        () => withTimers(() async {
          final server = await started();
          await exits(1, closes: 1);
          await exits(0, closes: 0);
          for (var i = 0; i < 4; i++) {
            await startsInVain();
          }
          await restart();
          final fifth = children.length - 1;
          final swap = server.swap();
          await until(() => children.length >= fifth + 3);
          expect(children, hasLength(fifth + 3));
          await exits(fifth);
          expect(server.exitCode, 0);
          expect(
            log.hasLogged(LogLevel.error, 'a swap is under way, trying again'),
            isTrue,
          );
          // The ports of the other bank.
          await listen(2);
          await listen(3);
          expect(await swap, isA<Swapped>());
          expect(server.exitCode, 0);
        }),
      );
    });

    test(
      'a stop cancels the restart that waits',
      () => withTimers(() async {
        final server = supervisor();
        await server.start();
        timers.clear();
        children.single.exit(1);
        await pumpEventQueue();
        final restart = timers.single.$2;
        expect(restart.isActive, isTrue);
        await server.stop();
        expect(restart.isActive, isFalse);
        expect(children, hasLength(1));
      }),
    );
  });

  test('Supervisor: a respawn that cannot spawn its isolate is a crash, '
      'tried again; a stop cancels the one that waits', () async {
    final log = MemoryHandler();
    // A factory that can be sent to an isolate until the test puts a port in
    // what it captures.
    final captured = <Object>[];
    final supervisor = Supervisor(
      _factory(captured),
      ServeOptions(
        host: '127.0.0.1',
        port: await freePort(),
        isolates: 1,
        handleSignals: false,
        readyTimeout: const Duration(seconds: 60),
      ),
      logger: Logger(handlers: [log]),
    );
    addTearDown(supervisor.stop);
    final timers = <Timer>[];
    await runZoned(
      () async {
        await supervisor.start();
        final unsendable = ReceivePort();
        addTearDown(unsendable.close);
        captured.add(unsendable);
        final server = _Isolates(supervisor, supervisor.ports.single);
        await server.crash();
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (!log.hasLogged(LogLevel.warning, 'respawning in 2s') &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(log.hasLogged(LogLevel.error, 'Respawn of worker 0'), isTrue);
        expect(log.hasLogged(LogLevel.warning, 'respawning in 2s'), isTrue);
        final waiting = timers.last;
        expect(waiting.isActive, isTrue);
        await supervisor.stop();
        expect(waiting.isActive, isFalse);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (duration == const Duration(seconds: 2)) {
            timers.add(timer);
          }
          return timer;
        },
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}

ApplicationFactory _factory(List<Object> captured) => () {
  // Read, so that the closure holds it.
  captured.length;
  return crashingApp();
};

final class _FakeTimer implements Timer {
  _FakeTimer(this._callback);

  final void Function() _callback;

  void fire() {
    if (isActive) {
      isActive = false;
      _callback();
    }
  }

  /// Whether it was cancelled before it was due.
  bool cancelled = false;

  @override
  bool isActive = true;

  @override
  void cancel() {
    cancelled |= isActive;
    isActive = false;
  }

  @override
  int get tick => isActive ? 0 : 1;
}

/// A server under a supervisor whose only worker the test crashes.
abstract interface class _Crashing {
  Future<void> crash();

  /// Completes once the worker that crashed was replaced.
  Future<void> replaced();
  Future<void> get done;
  int get exitCode;
}

Future<void> _expectStopsAt(
  int limit,
  Future<_Crashing> Function(int limit) start,
) async {
  final server = await start(limit);
  var stopped = false;
  unawaited(server.done.then((_) => stopped = true));
  for (var crash = 1; crash < limit; crash++) {
    await server.crash();
    await server.replaced().timeout(const Duration(seconds: 40));
    expect(stopped, isFalse, reason: 'stopped at crash $crash of $limit');
    expect(server.exitCode, 0);
  }
  await server.crash();
  await server.done.timeout(
    const Duration(seconds: 20),
    onTimeout: () => fail('still running after crash $limit of $limit'),
  );
  expect(server.exitCode, 1);
}

Application crashingApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/whoami', (_) => '${Isolate.current.hashCode}')
            ..get('/crash', (_) {
              Timer(const Duration(milliseconds: 50), Isolate.exit);
              return 'crashing';
            }),
        )
        .create();

final class _Isolates implements _Crashing {
  _Isolates(this.supervisor, this.port);

  static Future<_Isolates> start(int limit) async {
    final port = await freePort();
    final supervisor = Supervisor(
      crashingApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 1,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 5),
        readyTimeout: const Duration(seconds: 60),
      ),
      logger: Logger(minimumLevel: LogLevel.critical),
      maxCrashesPerMinute: limit,
    );
    addTearDown(supervisor.stop);
    await supervisor.start();
    return _Isolates(supervisor, port);
  }

  final Supervisor supervisor;
  final int port;
  String? _crashed;

  /// No kept-alive connection: those of a dead isolate stay open.
  Future<String?> _get(String path) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port$path'),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 2),
      );
      return await utf8.decodeStream(response);
    } on OSError {
      // No IOException: macOS says so of a connection that was reset.
      return null;
    } on IOException {
      return null;
    } on TimeoutException {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> crash() async {
    _crashed = await _get('/whoami');
    expect(_crashed, isNotNull);
    expect(await _get('/crash'), 'crashing');
  }

  @override
  Future<void> replaced() async {
    while (true) {
      final now = await _get('/whoami');
      if (now != null && now != _crashed) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  @override
  Future<void> get done => supervisor.done;

  @override
  int get exitCode => supervisor.exitCode;
}

final class _Processes implements _Crashing {
  static Future<_Processes> start(int limit) async {
    final server = _Processes();
    final port = await freePort();
    final supervisor = server.supervisor = ProcessSupervisor(
      executable: 'unused',
      arguments: const [],
      options: ServeOptions(
        host: '127.0.0.1',
        port: port,
        shutdownTimeout: const Duration(seconds: 5),
      ),
      processes: 1,
      logger: Logger(minimumLevel: LogLevel.critical),
      maxCrashesPerMinute: limit,
      handleSignals: false,
      startProcess:
          (executable, arguments, {workingDirectory, environment}) async {
            await server._listen(port);
            final child = _FakeChild();
            server.children.add(child);
            return child;
          },
    );
    addTearDown(supervisor.stop);
    await supervisor.start();
    return server;
  }

  late final ProcessSupervisor supervisor;
  final List<_FakeChild> children = [];

  /// What listens on the port in the place of the child, so that it is
  /// ready; it goes with the child.
  late ServerSocket _listener;

  Future<void> _listen(int port) async {
    final listener = _listener = await ServerSocket.bind('127.0.0.1', port);
    addTearDown(listener.close);
    listener.listen((socket) => socket.destroy());
  }

  @override
  Future<void> crash() async {
    final at = _listener.port;
    await _listener.close();
    await untilNobodyListens(at);
    children.last.exit(1);
  }

  @override
  Future<void> replaced() async {
    final crashed = children.length;
    while (children.length == crashed) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  @override
  Future<void> get done => supervisor.done;

  @override
  int get exitCode => supervisor.exitCode;
}

final class _FakeChild implements Process {
  final Completer<int> _exit = Completer<int>();

  void exit(int code) {
    if (!_exit.isCompleted) {
      _exit.complete(code);
    }
  }

  @override
  int get pid => 1;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  // ignore: close_sinks
  final StreamController<List<int>> _stdin = StreamController()
    ..stream.listen((_) {});

  @override
  // ignore: close_sinks
  late final IOSink stdin = IOSink(_stdin);

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    exit(0);
    return true;
  }
}
