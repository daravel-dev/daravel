import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `ProcessSupervisor.swap()` (#447): a new generation of the children on
/// the other bank of ports, from the executable at the launcher's path; it
/// takes over once every new child answers its readiness path with 200,
/// and is killed, the old one serving on, when it does not. The children
/// are fakes; the test answers their readiness itself, on their ports.
void main() {
  /// Four free consecutive ports below the ephemeral ranges: two banks of
  /// two children.
  Future<int> freePorts() async {
    final random = Random();
    while (true) {
      final port = 20000 + random.nextInt(12000);
      final bound = <ServerSocket>[];
      try {
        for (var i = 0; i < 4; i++) {
          bound.add(await ServerSocket.bind('127.0.0.1', port + i));
        }
        return port;
      } on SocketException {
        // Taken: try another.
      } finally {
        for (final socket in bound) {
          await socket.close();
        }
      }
    }
  }

  late int port;
  late List<_FakeChild> children;
  late Map<int, HttpServer> servers;

  /// What the server on [port] answers on `/up/ready`.
  final ready = <int, int>{};

  /// While set, a start of the first generation waits for it.
  Completer<void>? holdFirstGeneration;

  setUp(() async {
    port = await freePorts();
    children = [];
    servers = {};
    ready.clear();
    holdFirstGeneration = null;
  });

  tearDown(() async {
    for (final server in servers.values) {
      await server.close(force: true);
    }
  });

  /// Something listening on [at], answering `/up/ready` with [ready].
  Future<void> listen(int at, {int status = 200}) async {
    ready[at] = status;
    final server = servers[at] = await HttpServer.bind('127.0.0.1', at);
    server.listen((request) {
      request.response.statusCode = request.uri.path == '/up/ready'
          ? ready[at]!
          : 200;
      unawaited(request.response.close());
    });
  }

  ProcessSupervisor supervisor({
    Duration readyTimeout = const Duration(seconds: 3),
    String Function()? nextExecutable,
    int maxCrashesPerMinute = 5,
  }) => ProcessSupervisor(
    executable: 'release-1/server',
    arguments: const ['serve'],
    options: ServeOptions(
      host: '127.0.0.1',
      port: port,
      readyTimeout: readyTimeout,
      shutdownTimeout: const Duration(seconds: 2),
    ),
    processes: 2,
    maxCrashesPerMinute: maxCrashesPerMinute,
    logger: Logger(minimumLevel: .critical),
    handleSignals: false,
    readinessPath: '/up/ready',
    nextExecutable: nextExecutable,
    startProcess: (executable, arguments, {environment}) async {
      if (environment!['DARAVEL_PROCESS_GENERATION'] == '0') {
        await holdFirstGeneration?.future;
      }
      final child = _FakeChild(
        1000 + children.length,
        executable: executable,
        environment: environment,
      );
      children.add(child);
      return child;
    },
  );

  Future<ProcessSupervisor> started({
    Duration readyTimeout = const Duration(seconds: 3),
    String Function()? nextExecutable,
    int maxCrashesPerMinute = 5,
  }) async {
    await listen(port);
    await listen(port + 1);
    final manager = supervisor(
      readyTimeout: readyTimeout,
      nextExecutable: nextExecutable,
      maxCrashesPerMinute: maxCrashesPerMinute,
    );
    addTearDown(manager.stop);
    await manager.start();
    return manager;
  }

  test('the upstream lists both banks; the first generation is on the '
      'first', () async {
    final manager = await started();
    expect(manager.generation, 0);
    expect(manager.ports, [port, port + 1]);
    final block = manager.upstreamBlock();
    for (var i = 0; i < 4; i++) {
      expect(block, contains('server 127.0.0.1:${port + i}'));
    }
    expect(children.map((c) => c.environment['APP_PORT']), [
      '$port',
      '${port + 1}',
    ]);
    expect(children.map((c) => c.environment['DARAVEL_PROCESS_GENERATION']), [
      '0',
      '0',
    ]);
  });

  test('a swap starts the executable at the launcher path on the other '
      'bank, waits for its readiness, then stops the old generation', () async {
    final manager = await started(nextExecutable: () => 'release-2/server');
    await listen(port + 2, status: 503);
    await listen(port + 3);
    final outcome = manager.swap();
    await pumpUntil(() => children.length == 4);
    final fresh = children.sublist(2);
    expect(fresh.map((c) => c.executable), everyElement('release-2/server'));
    expect(fresh.map((c) => c.environment['APP_PORT']), [
      '${port + 2}',
      '${port + 3}',
    ]);
    expect(
      fresh.map((c) => c.environment['DARAVEL_PROCESS_GENERATION']),
      everyElement('1'),
    );
    // Not ready yet: the old generation serves on, untouched.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(children[0].signals, isEmpty);
    ready[port + 2] = 200;
    final result = await outcome;
    expect(result, isA<Swapped>());
    expect((result as Swapped).generation, 1);
    expect(children[0].signals, [ProcessSignal.sigterm]);
    expect(children[1].signals, [ProcessSignal.sigterm]);
    expect(fresh.map((c) => c.signals), everyElement(isEmpty));
    expect(manager.generation, 1);
    expect(manager.ports, [port + 2, port + 3]);
  });

  test('a generation that is not ready in time is killed and the old one '
      'serves on', () async {
    final manager = await started(
      readyTimeout: const Duration(milliseconds: 800),
    );
    await listen(port + 2, status: 503);
    await listen(port + 3);
    final result = await manager.swap();
    expect(result, isA<SwapRolledBack>());
    expect((result as SwapRolledBack).reason, contains('${port + 2}'));
    expect(children[2].signals, [ProcessSignal.sigkill]);
    expect(children[3].signals, [ProcessSignal.sigkill]);
    expect(children[0].signals, isEmpty);
    expect(manager.generation, 0);
    expect(manager.ports, [port, port + 1]);
    // And a later swap may succeed.
    ready[port + 2] = 200;
    expect(await manager.swap(), isA<Swapped>());
    expect(manager.generation, 1);
  });

  test(
    'a new child that exits before it is ready rolls back at once',
    () async {
      final manager = await started(readyTimeout: const Duration(seconds: 30));
      final watch = Stopwatch()..start();
      final outcome = manager.swap();
      await pumpUntil(() => children.length == 4);
      children[3].exit(3);
      final result = await outcome;
      expect(result, isA<SwapRolledBack>());
      expect((result as SwapRolledBack).reason, contains('exited (3)'));
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      expect(children[0].signals, isEmpty);
      expect(manager.generation, 0);
    },
  );

  test('a swap asked for during a swap is refused, not queued', () async {
    final manager = await started();
    await listen(port + 2, status: 503);
    await listen(port + 3);
    final first = manager.swap();
    await pumpUntil(() => children.length == 4);
    final second = await manager.swap();
    expect(second, isA<SwapRolledBack>());
    expect((second as SwapRolledBack).reason, contains('already'));
    expect(children, hasLength(4), reason: 'nothing more started');
    ready[port + 2] = 200;
    expect(await first, isA<Swapped>());
  });

  test('after a swap an old child that exits is not restarted, and a new '
      'child that crashes is restarted from the new executable on its '
      'bank; the crashes count from the swap', () async {
    final manager = await started(
      nextExecutable: () => 'release-2/server',
      maxCrashesPerMinute: 1,
    );
    // One crash of the old generation: restarted, the limit reached.
    children[1].exit(1);
    await pumpUntil(() => children.length == 3, timeout: 5);
    await listen(port + 2);
    await listen(port + 3);
    expect(await manager.swap(), isA<Swapped>());
    expect(children, hasLength(5), reason: 'the old ones exited on SIGTERM');
    children[4].exit(1);
    await pumpUntil(() => children.length == 6, timeout: 5);
    expect(children[5].executable, 'release-2/server');
    expect(children[5].environment['APP_PORT'], '${port + 3}');
    expect(children[5].environment['DARAVEL_PROCESS_GENERATION'], '1');
    expect(manager.exitCode, 0);
    // The old generation is gone: a stop waits for nothing of it.
    final watch = Stopwatch()..start();
    await manager.stop();
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 1500)));
  });

  test('an old child that crashed during a swap is not restarted once the '
      'new generation took over', () async {
    final manager = await started();
    await listen(port + 2, status: 503);
    await listen(port + 3);
    final outcome = manager.swap();
    await pumpUntil(() => children.length == 4);
    // Restarted after a second, unless the swap is over by then.
    children[0].exit(1);
    ready[port + 2] = 200;
    expect(await outcome, isA<Swapped>());
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(children, hasLength(4));
    expect(children.sublist(2).map((c) => c.signals), everyElement(isEmpty));
  });

  test('an old child restarting while the swap takes over is stopped with '
      'its generation, not put over the new one', () async {
    final manager = await started();
    await listen(port + 2);
    await listen(port + 3);
    final hold = holdFirstGeneration = Completer<void>();
    children[0].exit(1);
    // The restart, a second on, waits in its start.
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(await manager.swap(), isA<Swapped>());
    hold.complete();
    await pumpUntil(() => children.length == 5);
    expect(children[4].environment['DARAVEL_PROCESS_GENERATION'], '0');
    expect(children[4].signals, [ProcessSignal.sigterm]);
    expect(children.sublist(2, 4).map((c) => c.signals), everyElement(isEmpty));
    // The new child at that index is still the one restarted on a crash.
    children[2].exit(1);
    await pumpUntil(() => children.length == 6, timeout: 5);
    expect(children[5].environment['APP_PORT'], '${port + 2}');
  });

  test('stop() during a swap stops both generations at once', () async {
    final manager = await started(readyTimeout: const Duration(seconds: 30));
    await listen(port + 2, status: 503);
    await listen(port + 3);
    final outcome = manager.swap();
    await pumpUntil(() => children.length == 4);
    final watch = Stopwatch()..start();
    await manager.stop();
    expect(children.every((c) => c.exited), isTrue);
    final result = await outcome;
    expect(result, isA<SwapRolledBack>());
    expect((result as SwapRolledBack).reason, contains('stopping'));
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });
}

Future<void> pumpUntil(bool Function() done, {int timeout = 3}) async {
  final deadline = DateTime.now().add(Duration(seconds: timeout));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

final class _FakeChild implements Process {
  _FakeChild(this.pid, {required this.executable, required this.environment});

  @override
  final int pid;

  final String executable;

  final Map<String, String> environment;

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
    exit(signal == ProcessSignal.sigkill ? -9 : 0);
    return true;
  }
}
