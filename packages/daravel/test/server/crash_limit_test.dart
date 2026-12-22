import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/crash_window.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

/// `maxCrashesPerMinute` means the same in both supervisors (#994): the
/// crash that reaches it stops the server with exit code 1, the ones before
/// it are started again. Each is driven to exactly that crash.
void main() {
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
    final start = DateTime(2026, 12, 22, 12);
    DateTime at(int seconds) => start.add(Duration(seconds: seconds));

    test('are restarted after 1, 2, 4 and 8 seconds; the fifth is not', () {
      final crashes = CrashWindow(5);
      expect(
        [for (var i = 0; i < 5; i++) crashes.add(at(i))],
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
      final crashes = CrashWindow(100);
      final waits = [for (var i = 0; i < 20; i++) crashes.add(at(i))];
      expect(waits.skip(5), everyElement(const Duration(seconds: 32)));
    });

    test('are forgotten after it, and by a clear', () {
      final crashes = CrashWindow(2);
      expect(crashes.add(at(0)), const Duration(seconds: 1));
      expect(crashes.add(at(61)), const Duration(seconds: 1));
      crashes.clear();
      expect(crashes.add(at(62)), const Duration(seconds: 1));
      expect(crashes.add(at(63)), isNull);
    });
  });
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
    // Something listens on the port of the child: it is ready.
    final listener = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(listener.close);
    listener.listen((socket) => socket.destroy());
    final server = _Processes();
    final supervisor = server.supervisor = ProcessSupervisor(
      executable: 'unused',
      arguments: const [],
      options: ServeOptions(
        host: '127.0.0.1',
        port: listener.port,
        shutdownTimeout: const Duration(seconds: 5),
      ),
      processes: 1,
      logger: Logger(minimumLevel: LogLevel.critical),
      maxCrashesPerMinute: limit,
      handleSignals: false,
      startProcess: (executable, arguments, {environment}) async {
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

  @override
  Future<void> crash() async => children.last.exit(1);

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

  @override
  IOSink get stdin => throw UnsupportedError('no stdin in a fake child');

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    exit(0);
    return true;
  }
}
