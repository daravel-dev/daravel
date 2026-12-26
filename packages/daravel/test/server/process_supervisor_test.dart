import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `ProcessSupervisor` (ADR-027): N copies of a program on consecutive
/// ports, each told its index, restarted when they exit, stopped together.
void main() {
  // Compiled once: a start of the source needs 12 s of processor time, on a
  // busy machine 107 s on the clock, and a test here waits for two in a row.
  final built = Directory.systemTemp.createTempSync('daravel_child_');
  final script = p.join(built.path, 'child_server.dill');

  setUpAll(() async {
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      p.join('test', 'server', 'fixtures', 'child_server.dart'),
      '-o',
      script,
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
  });

  tearDownAll(() {
    try {
      built.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file of a child that has just ended.
    }
  });

  /// A port whose next one is free too: the children take `port` and
  /// `port + 1`. Checking only `port` let another test's server sit on
  /// `port + 1` and pass the readiness probe for child 1 (CI, the oldest SDK).
  ///
  /// Picked below every ephemeral range (Linux 32768+, macOS and Windows
  /// 49152+): a port the OS hands out for `bind(0)` is also handed out as
  /// the source port of outgoing connections, and the parallel test files
  /// make many, so `port + 1` could be taken before a child bound it
  /// (CI, ubuntu, "Address already in use").
  Future<int> freePort() async {
    final random = Random();
    while (true) {
      final port = 20000 + random.nextInt(12000);
      ServerSocket? first;
      try {
        first = await ServerSocket.bind('127.0.0.1', port);
        final second = await ServerSocket.bind('127.0.0.1', port + 1);
        await second.close();
        return port;
      } on SocketException {
        // Taken: try another pair.
      } finally {
        await first?.close();
      }
    }
  }

  /// The child's answer on [port]. Bounded, so a child that accepts and
  /// never answers fails the test with a reason instead of hanging it.
  Future<Map<String, Object?>> ask(int port) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      return await () async {
        final request = await client.get('127.0.0.1', port, '/');
        final response = await request.close();
        final body = await response.transform(utf8.decoder).join();
        return jsonDecode(body) as Map<String, Object?>;
      }().timeout(const Duration(seconds: 10));
    } finally {
      client.close(force: true);
    }
  }

  ProcessSupervisor supervisor(
    int port, {
    Map<String, String> env = const {},
  }) => ProcessSupervisor(
    executable: Platform.resolvedExecutable,
    arguments: [script],
    options: ServeOptions(
      host: '127.0.0.1',
      port: port,
      // A child is a fresh `dart` process, and the crash test's one deadline
      // covers two starts of the same child.
      readyTimeout: const Duration(seconds: 180),
      shutdownTimeout: const Duration(seconds: 5),
    ),
    processes: 2,
    logger: Logger(minimumLevel: .warning),
    environment: env,
    handleSignals: false,
  );

  test(
    'runs two children on consecutive ports and stops them',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final port = await freePort();
      final manager = supervisor(port);
      // Also when start() throws: its children would otherwise outlive the
      // test. After the stop() below, this one only returns its future.
      addTearDown(manager.stop);
      await manager.start();
      expect(manager.ports, [port, port + 1]);
      expect(await ask(port), {'index': 0, 'port': port, 'count': '2'});
      expect(await ask(port + 1), {'index': 1, 'port': port + 1, 'count': '2'});
      expect(
        manager.upstreamBlock(),
        contains('server 127.0.0.1:$port max_fails=0;'),
      );
      expect(
        manager.upstreamBlock(),
        contains('server 127.0.0.1:${port + 1} max_fails=0;'),
      );
      await manager.stop();
      expect(manager.exitCode, 0);
      // Refused, or cut off mid-header on a loaded Windows runner: both mean
      // the server is gone.
      await expectLater(ask(port), throwsA(isA<IOException>()));
    },
  );

  test(
    'a stop during the checks of a swap starts no new child',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final log = MemoryHandler();
      final manager = ProcessSupervisor(
        executable: Platform.resolvedExecutable,
        arguments: [script],
        options: ServeOptions(
          host: '127.0.0.1',
          port: await freePort(),
          readyTimeout: const Duration(seconds: 180),
        ),
        processes: 1,
        logger: Logger(handlers: [log]),
        handleSignals: false,
      );
      addTearDown(manager.stop);
      await manager.start();
      // swap yields at the executable check, before any launch.
      final swapping = manager.swap();
      await manager.stop();
      expect(await swapping, isA<SwapRolledBack>());
      final starts = log.matching(LogLevel.info, 'Process 0 (pid');
      expect(starts.map((r) => r.message), hasLength(1));
    },
  );

  test(
    'a child that exits is started again',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final port = await freePort();
      final marker = File(
        p.join(Directory.systemTemp.path, 'daravel_crash_$pid.marker'),
      );
      addTearDown(() {
        if (marker.existsSync()) {
          marker.deleteSync();
        }
      });
      final manager = supervisor(
        port,
        env: {'CRASH_INDEX': '1', 'CRASH_ONCE': marker.path},
      );
      // Tear-downs run last first: the children stop before the marker goes,
      // or a leftover child 1 would crash again during the next test (CI).
      addTearDown(manager.stop);
      // Child 1 exits once with code 3 before listening; the supervisor
      // respawns it after a second and readiness waits for the respawn.
      await manager.start();
      expect(marker.existsSync(), isTrue, reason: 'the first child crashed');
      expect(await ask(port + 1), containsPair('index', 1));
      await manager.stop();
      expect(manager.exitCode, 0);
    },
  );

  test(
    'children stop when the supervisor is killed outright',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final port = await freePort();
      final parent = await Process.start(Platform.resolvedExecutable, [
        p.join('test', 'server', 'fixtures', 'supervisor_main.dart'),
        '$port',
      ]);
      // A failed wait or answer would leave the supervisor and its children
      // running; killing it closes their stdin, and they exit. Not once it
      // has exited: its pid may belong to another process by then.
      var exited = false;
      unawaited(parent.exitCode.then((_) => exited = true));
      addTearDown(() async {
        if (!exited) {
          parent.kill(ProcessSignal.sigkill);
          await parent.exitCode.timeout(const Duration(seconds: 20));
        }
      });
      // Both pipes are read to the end, so the supervisor (which forwards
      // its children's output) never blocks on a full pipe, and what it
      // printed explains a failure.
      final output = <String>[];
      final ready = Completer<void>();
      parent.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            output.add(line);
            if (line == 'ready' && !ready.isCompleted) {
              ready.complete();
            }
          });
      parent.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(output.add);
      // Above the fixture's own readyTimeout of 180 seconds.
      await ready.future.timeout(
        const Duration(seconds: 240),
        onTimeout: () => fail('no "ready":\n${output.join('\n')}'),
      );
      expect(await ask(port + 1), containsPair('index', 1));
      // No signal handler runs: TerminateProcess on Windows, SIGKILL here.
      parent.kill(ProcessSignal.sigkill);
      await parent.exitCode.timeout(const Duration(seconds: 20));
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      for (final target in [port, port + 1]) {
        while (true) {
          try {
            await ask(target);
          } on TimeoutException {
            // Accepts but does not answer: still there, keep waiting.
          } on Object {
            break; // Refused: the child is gone.
          }
          if (DateTime.now().isAfter(deadline)) {
            fail(
              'the child on port $target outlived its supervisor:\n'
              '${output.join('\n')}',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    },
  );
  test('selfArguments repeats the script under the dart VM', () {
    final args = selfArguments(['serve', '--port=1']);
    expect(args.last, '--port=1');
    expect(args, contains('serve'));
    if (Platform.script.toFilePath().endsWith('.dart')) {
      expect(args, contains(Platform.script.toFilePath()));
    }
  });
}
