import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/exit_backstop.dart';
import 'package:daravel/src/server/memory_watch.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';
import 'support/memory_probe.dart';

/// What a server near its memory limit does, seen from outside: its
/// answers, its exit code and the signals its processes get. The readings
/// are the test's (support/memory_probe.dart).
void main() {
  late FakeMemory memory;
  late Directory directory;

  setUp(() async {
    memory = FakeMemory(every: const Duration(milliseconds: 50))..install();
    addTearDown(() => MemoryProbe.current = const MemoryProbe());
    // The server stops for its memory in the process of the tests.
    ExitBackstop.enabled = false;
    directory = await Directory.systemTemp.createTemp('daravel_memory_');
    addTearDown(() => directory.delete(recursive: true));
  });

  Future<(int, String)> get(int port, String path) async {
    final client = HttpClient();
    try {
      final request = await client.get('127.0.0.1', port, path);
      final response = await request.close();
      return (response.statusCode, await utf8.decodeStream(response));
    } finally {
      client.close(force: true);
    }
  }

  Future<void> until(String what, FutureOr<bool> Function() condition) async {
    final watch = Stopwatch()..start();
    while (!await condition()) {
      if (watch.elapsed > const Duration(seconds: 60)) {
        fail('$what did not happen');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  for (final isolates in [1, 2]) {
    group('serveWith with $isolates isolate(s)', () {
      Future<(int, Future<int>)> serve(Map<String, String> settings) async {
        final port = await freePort();
        final code = Application.serveWith(
          _factory(directory.path, settings),
          host: '127.0.0.1',
          port: port,
          isolates: isolates,
        );
        await until('the start', () async {
          try {
            return (await get(port, '/up')).$1 == 200;
          } on SocketException {
            return false;
          }
        });
        return (port, code);
      }

      test('drains at the restart threshold and returns 12: the request in '
          'flight is answered', () async {
        final (port, code) = await serve({
          'SERVER_MEMORY_RESTART_PERCENT': '90',
        });
        final slow = get(port, '/slow');
        await until('the request', File('${directory.path}/slow').existsSync);
        memory.percent = 95;
        expect(await slow, (200, 'done'));
        expect(await code, MemoryThresholds.exitCode);
      });

      test('fails readiness, not liveness, from the warning on when told, '
          'and passes again', () async {
        final (port, code) = await serve({
          'SERVER_MEMORY_RESTART_PERCENT': '90',
          'SERVER_MEMORY_FAIL_READINESS': 'true',
        });
        memory.percent = 85;
        late String body;
        // The restart comes eleven readings later: the first answer that
        // fails takes the memory down before it.
        await until('readiness failing', () async {
          final answer = await get(port, '/up/ready');
          body = answer.$2;
          return answer.$1 == 503;
        });
        memory.percent = 10;
        expect(jsonDecode(body), {
          'status': 'failing',
          'checks': {
            'memory': {'ok': false},
          },
        });
        expect((await get(port, '/up')).$1, 200);
        await until(
          'readiness passing',
          () async => (await get(port, '/up/ready')).$1 == 200,
        );
        memory.percent = 95;
        expect(await code, MemoryThresholds.exitCode);
      });

      // A server of several isolates is stopped by a signal only.
      if (isolates == 1) {
        test('only warns by default', () async {
          final (port, code) = await serve({});
          memory.percent = 99;
          final reads = memory.reads;
          await until('30 readings', () => memory.reads > reads + 30);
          expect((await get(port, '/up/ready')).$1, 200);
          expect((await get(port, '/stop')).$1, 200);
          expect(await code, 0);
        });
      }
    });
  }

  group('APP_PROCESSES', () {
    final graceful = Platform.isWindows
        ? ProcessSignal.sigkill
        : ProcessSignal.sigterm;
    late MemoryHandler log;
    late List<_FakeChild> started;
    late ProcessSupervisor supervisor;

    /// A supervisor of three children on ports of their own; each holds
    /// what [held] says for its index, once and again after a restart.
    Future<void> start(
      List<int> held, {
      Duration minUptime = Duration.zero,
      Future<void> Function(_FakeChild child)? beforeListening,
      String executable = 'unused',
      Duration readyTimeout = const Duration(seconds: 30),
      Duration shutdownTimeout = const Duration(seconds: 30),
    }) async {
      memory = FakeMemory(minUptime: minUptime)
        ..held = {}
        ..install();
      log = MemoryHandler();
      started = [];
      supervisor = ProcessSupervisor(
        executable: executable,
        arguments: const [],
        options: ServeOptions(
          host: '127.0.0.1',
          port: await freePort(held.length),
          memory: const MemoryThresholds(restartPercent: 90),
          readyTimeout: readyTimeout,
          shutdownTimeout: shutdownTimeout,
        ),
        processes: held.length,
        logger: Logger(handlers: [log]),
        handleSignals: false,
        startProcess:
            (executable, arguments, {workingDirectory, environment}) async {
              final index = int.parse(environment!['DARAVEL_PROCESS_INDEX']!);
              final child = _FakeChild(
                1000 + started.length,
                index,
                int.parse(environment['DARAVEL_PROCESS_GENERATION']!),
              );
              started.add(child);
              memory.held![child.pid] = held[index];
              unawaited(() async {
                await beforeListening?.call(child);
                await child.listen(int.parse(environment['APP_PORT']!));
              }());
              return child;
            },
      );
      await supervisor.start();
      addTearDown(supervisor.stop);
    }

    test('replaces the process that holds the most, and the next one only '
        'once it listens again', () async {
      final slow = Completer<void>();
      await start(
        [20, 50, 25],
        beforeListening: (child) async {
          if (child.pid >= 1003) {
            await slow.future;
          }
        },
      );
      memory.percent = 95;
      await until('the replacement', () => started.length == 4);
      expect(started[1].signals, [graceful]);
      expect(started[3].index, 1);
      final reads = memory.reads;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(memory.reads, reads, reason: 'nothing is read meanwhile');
      expect(started, hasLength(4));
      expect(started[0].signals.followedBy(started[2].signals), isEmpty);
      // The new one holds little: the next is the heaviest left.
      memory.held![1003] = 5;
      slow.complete();
      await until('the second replacement', () => started.length == 5);
      expect(started[2].signals, [graceful]);
      expect(started[0].signals, isEmpty);
      memory.percent = 10;
      // Not crashes: five of them would stop the server.
      expect(supervisor.exitCode, 0);
      expect(log.records.where((r) => r.message.contains('exited')), isEmpty);
    });

    test('reads again only once the supervisor itself has seen the '
        'replacement listen', () async {
      await start(
        [20, 50, 25],
        beforeListening: (child) async {
          if (child.pid == 1003) {
            child.closesOnce = true;
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
        },
      );
      memory.percent = 95;
      await until('the replacement', () => started.length == 4);
      final reads = memory.reads;
      await until('more readings', () => memory.reads > reads + 3);
      memory.percent = 10;
      expect(
        log.records.where((r) => r.message.contains('no restart')),
        isEmpty,
      );
    });

    test('goes on reading when the replacement hangs, and takes no other away '
        'until one listens', () async {
      final hangs = Completer<void>();
      final held = [20, 50, 25];
      await start(
        held,
        readyTimeout: const Duration(milliseconds: 600),
        beforeListening: (child) async {
          if (child.pid >= 1003) {
            await hangs.future;
          }
        },
      );
      memory.percent = 95;
      await until('its end', () => started.length > 3 && started[3].exited);
      expect(started[3].signals, [graceful]);
      final reads = memory.reads;
      await until('more readings', () => memory.reads > reads + 20);
      await until(
        'the next try',
        () => started.length > 4 && started[4].signals.isNotEmpty,
      );
      // Once, and for this reason alone, though the server holds less than
      // half of the memory whenever no process 1 runs.
      expect(
        log.records
            .map((r) => r.message)
            .where((message) => message.contains('no restart')),
        [contains('no restart: process 1 exited and does not listen')],
      );
      // The memory falls meanwhile, and rises again.
      memory.percent = 10;
      await until(
        'the all-clear',
        () => log.records.any((r) => r.message.contains('back under')),
      );
      expect(started[0].signals.followedBy(started[2].signals), isEmpty);
      // The next one that starts holds little.
      held[1] = held[2] = 5;
      hangs.complete();
      // It may have been started before that already.
      await until('process 1', () => started.last.listening);
      memory.percent = 95;
      await until('the next one', () => started[2].signals.isNotEmpty);
      memory.percent = 10;
      expect(started[2].signals, [graceful]);
      expect(started[0].signals, isEmpty);
      expect(supervisor.exitCode, 0);
      // Each hang is told once.
      expect(
        log.records.where((r) => r.message.contains('did not listen')).length,
        started.where((c) => c.index == 1 && c.signals.isNotEmpty).length - 1,
      );
    });

    test('asks every process for a collection first', () async {
      await start([30, 30, 30]);
      memory
        ..onCollect = (() => memory.percent = 85)
        ..percent = 95;
      await until(
        'the warning',
        () => log.records.any((r) => r.message.startsWith('Memory: 85%')),
      );
      expect(started.map((child) => child.input), everyElement(['collect\n']));
      expect(memory.collections, 1);
      expect(started, hasLength(3));
    });

    test('keeps a process that started a moment ago', () async {
      await start([30, 30, 30], minUptime: const Duration(minutes: 5));
      memory.percent = 95;
      await until(
        'the refusal',
        () => log.records.any((r) => r.message.contains('no restart')),
      );
      final reads = memory.reads;
      await until('more readings', () => memory.reads > reads + 20);
      expect(started, hasLength(3));
    });

    /// Until the heaviest child of three has been told to drain, which it
    /// does only when the test ends it.
    Future<_FakeChild> draining({
      Future<void> Function(_FakeChild child)? beforeListening,
    }) async {
      await start([20, 50, 25], beforeListening: beforeListening);
      final child = started[1]..drains = true;
      memory.percent = 95;
      await until('the drain', () => child.signals.isNotEmpty);
      return child;
    }

    test('goes on when nothing ends the process that was to go', () async {
      await start([20, 50, 25], shutdownTimeout: Duration.zero);
      final child = started[1]..drains = true;
      memory.percent = 95;
      await until('the drain', () => child.signals.isNotEmpty);
      final reads = memory.reads;
      await until('more readings', () => memory.reads > reads);
      expect(child.signals.last, ProcessSignal.sigkill);
      expect(started[0].signals.followedBy(started[2].signals), isEmpty);
      child.end();
    });

    test('takes none away when its program is gone', () async {
      final program = File('${directory.absolute.path}/server')..createSync();
      await start([30, 50], executable: program.path);
      program.deleteSync();
      memory.percent = 95;
      await until(
        'the refusal',
        () => log.records.any((r) => r.message.contains('no restart')),
      );
      expect(
        log.records.map((r) => r.message),
        contains(contains('its program ${program.path} is gone')),
      );
      expect(started.expand((child) => child.signals), isEmpty);
    });

    test('a stop while one drains waits for it and starts none', () async {
      final child = await draining();
      var done = false;
      final stopping = supervisor.stop().then((_) => done = true);
      await until('the others', () => started[0].exited && started[2].exited);
      expect(done, isFalse);
      // A second signal would end it at once: it no longer listens for one.
      expect(child.signals, [graceful]);
      child.end();
      await stopping.timeout(const Duration(seconds: 10));
      expect(started, hasLength(3));
      expect(supervisor.exitCode, 0);
    });

    test('a swap while one drains takes over: each process of the new '
        'generation runs once, and none of the old', () async {
      final child = await draining();
      final swapping = supervisor.swap();
      await until('the new generation', () => started.length == 6);
      await until('the flip', () => supervisor.generation == 1);
      await pumpEventQueue();
      expect(child.signals, [graceful]);
      child.end();
      expect(await swapping, isA<Swapped>());
      memory.percent = 10;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final running = started.where((child) => !child.exited).toList();
      expect(running.map((child) => child.generation), everyElement(1));
      expect(running.map((child) => child.index).toList()..sort(), [0, 1, 2]);
    });

    test('a swap while the replacement starts takes over too, and the watch '
        'goes on', () async {
      final child = await draining(
        beforeListening: (child) =>
            child.pid == 1003 ? Completer<void>().future : Future<void>.value(),
      );
      child.end();
      await until('the replacement', () => started.length == 4);
      expect(await supervisor.swap(), isA<Swapped>());
      memory.percent = 10;
      await until(
        'the old generation',
        () => started.every((c) => c.exited == (c.generation == 0)),
      );
      expect(started.where((child) => !child.exited), hasLength(3));
      final reads = memory.reads;
      await until('a reading', () => memory.reads > reads);
      expect(
        log.records.where((r) => r.message.contains('did not listen')),
        isEmpty,
      );
    });

    test('a crash of another meanwhile is a crash still, and is started '
        'again', () async {
      final child = await draining();
      started[0].end();
      await until('its restart', () => started.length == 4);
      expect(started[3].index, 0);
      child.end();
      await until('the replacement', () => started.length == 5);
      expect(started[4].index, 1);
      expect(
        log.records.where((r) => r.message.contains('exited')),
        hasLength(1),
      );
    });

    test('takes none away while another does not listen', () async {
      await start([30, 40, 30]);
      await started[2].close();
      memory.percent = 95;
      await until(
        'the refusal',
        () => log.records.any(
          (r) => r.message.contains('process 2 does not listen'),
        ),
      );
      expect(started, hasLength(3));
      expect(started.expand((child) => child.signals), isEmpty);
    });
  });
}

final class _FakeChild implements Process {
  _FakeChild(this.pid, this.index, this.generation) {
    _stdin.stream.listen((bytes) => input.add(utf8.decode(bytes)));
  }

  @override
  final int pid;

  final int index;
  final int generation;

  /// Whether a signal only makes it drain, until [end].
  bool drains = false;

  /// Whether its port closes for a moment after the first connection.
  bool closesOnce = false;

  bool get exited => _exit.isCompleted;

  bool get listening => _server != null;

  final List<ProcessSignal> signals = [];
  final List<String> input = [];
  final Completer<int> _exit = Completer<int>();
  final StreamController<List<int>> _stdin = StreamController();
  ServerSocket? _server;
  bool _ending = false;

  /// Listens on [port], unless it has ended: the one started after it may be
  /// about to.
  Future<void> listen(int port) async {
    if (_ending) {
      return;
    }
    final server = await ServerSocket.bind('127.0.0.1', port);
    if (_ending) {
      await server.close();
      return;
    }
    _server = server
      ..listen((socket) async {
        socket.destroy();
        if (closesOnce) {
          closesOnce = false;
          await server.close();
          await Future<void>.delayed(const Duration(milliseconds: 300));
          await listen(port);
        }
      });
  }

  Future<void> close() async => _server?.close();

  @override
  late final IOSink stdin = IOSink(_stdin);

  @override
  Future<int> get exitCode => _exit.future;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  void end() => unawaited(_end());

  Future<void> _end() async {
    _ending = true;
    await close();
    await stdin.close();
    await _stdin.close();
    if (!_exit.isCompleted) {
      _exit.complete(0);
    }
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    if (!drains) {
      end();
    }
    return true;
  }
}

ApplicationFactory _factory(String directory, Map<String, String> settings) =>
    () => Application.configure(basePath: directory)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '$directory/db.sqlite',
          'SHUTDOWN_TIMEOUT': '10s',
          ...settings,
        })
        .withHealthChecks(const [], defaults: false)
        .withLogLevel(LogLevel.error)
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/slow', (_) async {
              File('$directory/slow').createSync();
              await Future<void>.delayed(const Duration(milliseconds: 900));
              return 'done';
            })
            ..get('/stop', (_) {
              unawaited(App.make<Application>().restart());
              return 'ok';
            }),
        )
        .create();
