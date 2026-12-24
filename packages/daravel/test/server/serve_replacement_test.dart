@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

/// A process of `APP_PROCESSES` whose boot never ends, with real processes
/// (fixtures/replaced_server.dart): the one that replaces another for its
/// memory, the one started again after a crash, and one at the first start.
void main() {
  late Directory programs;
  late String program;

  setUpAll(() async {
    programs = await Directory.systemTemp.createTemp('daravel_replaced_');
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'replaced_server.dart'),
      programs,
    );
  });
  tearDownAll(() => deleteTempDirectory(programs));

  Future<_Server> start({String? hang}) async {
    final directory = await Directory.systemTemp.createTemp('daravel_hang_');
    final port = await _freePorts();
    final server = _Server(directory, port);
    if (hang != null) {
      server.write('hang', hang);
    }
    await server.start(program);
    addTearDown(server.kill);
    return server;
  }

  /// A server whose process 1 is being replaced by one that hangs as [hang]
  /// says, until that one is told to stop.
  Future<_Server> replacing(String hang) async {
    final server = await start();
    await server.until(
      'three pids',
      () async => !(await server.pids).contains(null),
    );
    server
      ..serving = await server.pids
      ..write('hang', hang)
      ..write('heavy', '${server.serving[1]}')
      ..write('percent', '95');
    await server.seen('did not listen on port ${server.port + 1}');
    return server;
  }

  Timeout timeout() => const Timeout(Duration(minutes: 4));

  test(
    'a replacement that hangs is told to stop and tried again, while the '
    'others serve and the memory is watched on',
    timeout: timeout(),
    () async {
      final server = await replacing('wait');
      // The hung one heard the signal, and ended by itself.
      await server.seen('Received SIGTERM while starting');
      await server.until('a second try', () => server.boots(1).length >= 3);
      expect(server.log, isNot(contains('killing')));
      server.write('percent', '10');
      await server.seen('back under');
      expect(await server.pids, [server.serving[0], null, server.serving[2]]);
      server.unhang();
      await server.until(
        'process 1',
        () async => (await server.pids)[1] != null,
      );
      final pids = await server.pids;
      expect([pids[0], pids[2]], [server.serving[0], server.serving[2]]);
      expect(pids[1], isNot(server.serving[1]));
      expect(await server.stop(), 0, reason: server.log);
    },
  );

  test(
    'one that keeps its isolate busy, and hears no signal, is killed after '
    'SHUTDOWN_TIMEOUT',
    timeout: timeout(),
    () async {
      final server = await replacing('spin');
      final hung = server.boots(1).last;
      expect(_runs(hung), isTrue);
      await server.seen('Process $hung did not stop in time; killing.');
      server.unhang();
      await server.until(
        'process 1',
        () async => (await server.pids)[1] != null,
      );
      expect(_runs(hung), isFalse);
      final pids = await server.pids;
      expect([pids[0], pids[2]], [server.serving[0], server.serving[2]]);
      expect(await server.stop(), 0, reason: server.log);
    },
  );

  test(
    'a deploy (SIGHUP) meanwhile takes over, and leaves nothing of the old '
    'generation',
    timeout: timeout(),
    () async {
      final server = await replacing('spin');
      final hung = server.boots(1).last;
      server
        ..unhang()
        ..write('percent', '10')
        ..process.kill(ProcessSignal.sighup);
      await server.seen('Swapped to generation 1');
      expect(await server.pids, [null, null, null]);
      expect([hung, ...server.serving.nonNulls].where(_runs), isEmpty);
      final booted = server.boots(1).length;
      final fresh = await server.pidsFrom(server.port + 3);
      expect(fresh, everyElement(isNotNull));
      // Longer than the pause before a restart.
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(server.boots(1), hasLength(booted));
      expect(await server.pidsFrom(server.port + 3), fresh);
      expect(await server.stop(), 0, reason: server.log);
    },
  );

  test(
    'a stop meanwhile ends everything within SHUTDOWN_TIMEOUT',
    timeout: timeout(),
    () async {
      final server = await replacing('spin');
      final hung = server.boots(1).last;
      final watch = Stopwatch()..start();
      expect(await server.stop(), 0, reason: server.log);
      // It is killed two seconds after the timeout of two.
      expect(watch.elapsed, lessThan(const Duration(seconds: 12)));
      expect([hung, ...server.serving.nonNulls].where(_runs), isEmpty);
    },
  );

  test(
    'one started again after a crash is held to the same',
    timeout: timeout(),
    () async {
      final server = await start();
      // Not only that each answers: the supervisor looks now and then, and
      // one that ends before it was seen to listen fails the whole start.
      await server.seen('3 processes listening');
      server
        ..serving = await server.pids
        ..write('hang', 'wait');
      expect(server.serving, everyElement(isNotNull));
      Process.killPid(server.serving[1]!, ProcessSignal.sigkill);
      await server.seen('Received SIGTERM while starting');
      server.unhang();
      await server.until(
        'process 1',
        () async => (await server.pids)[1] != null,
      );
      final pids = await server.pids;
      expect([pids[0], pids[2]], [server.serving[0], server.serving[2]]);
      expect(await server.stop(), 0, reason: server.log);
    },
  );

  test(
    'a server whose processes hang at its start ends with an error, and '
    'leaves none of them',
    timeout: timeout(),
    () async {
      final server = await start(hang: 'spin');
      expect(await server.exit(), isNot(0));
      expect(server.log, contains('did not listen on port'));
      for (var i = 0; i < 3; i++) {
        expect(server.boots(i).where(_runs), isEmpty);
      }
    },
  );
}

/// Whether process [pid], a child of a server of these tests, still runs: a
/// pid can belong to another program by now.
bool _runs(int pid) {
  final shown = Process.runSync('ps', ['-o', 'args=', '-p', '$pid']).stdout;
  return '$shown'.contains('replaced_server');
}

/// The first of six free ports in a row (two banks of three), below every
/// ephemeral range (see process_supervisor_test.dart).
Future<int> _freePorts() async {
  final random = Random();
  while (true) {
    final port = 20000 + random.nextInt(12000);
    final sockets = <ServerSocket>[];
    try {
      for (var i = 0; i < 6; i++) {
        sockets.add(await ServerSocket.bind('127.0.0.1', port + i));
      }
      return port;
    } on SocketException {
      // Taken: try others.
    } finally {
      for (final socket in sockets) {
        await socket.close();
      }
    }
  }
}

final class _Server {
  _Server(this.directory, this.port);

  final Directory directory;
  final int port;
  late final Process process;
  final List<String> _output = [];
  final List<Future<void>> _read = [];
  bool _exited = false;

  /// The pids that served before the test began.
  List<int?> serving = const [];

  String get log => _output.join('\n');

  void write(String name, String value) =>
      File(p.join(directory.path, name)).writeAsStringSync(value, flush: true);

  void unhang() => File(p.join(directory.path, 'hang')).deleteSync();

  Future<void> start(String program) async {
    process = await Process.start(
      Platform.resolvedExecutable,
      [program, '$port'],
      environment: {
        'SERVED_DIRECTORY': directory.path,
        // Time enough for a boot on a busy machine, and what most of the
        // tests wait for once.
        'SERVER_READY_TIMEOUT': '10s',
        'SHUTDOWN_TIMEOUT': '2s',
      },
    );
    for (final stream in [process.stdout, process.stderr]) {
      _read.add(
        stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(_output.add)
            .asFuture<void>(),
      );
    }
    unawaited(process.exitCode.then((_) => _exited = true));
  }

  Future<void> until(String what, FutureOr<bool> Function() condition) async {
    final watch = Stopwatch()..start();
    while (!await condition()) {
      if (_exited || watch.elapsed > const Duration(seconds: 90)) {
        fail('$what: did not happen\n$log');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<void> seen(String text) => until(text, () => log.contains(text));

  /// The pids of the processes that began to boot as [index], in order.
  List<int> boots(int index) => [
    for (final line in _output)
      if (line.startsWith('boot $index ')) int.parse(line.split(' ').last),
  ];

  /// The pid that answers on each port of the first generation, or null.
  Future<List<int?>> get pids => pidsFrom(port);

  Future<List<int?>> pidsFrom(int first) =>
      Future.wait([for (var i = 0; i < 3; i++) _pid(first + i)]);

  Future<int?> _pid(int at) async {
    final client = HttpClient();
    try {
      return await () async {
        final request = await client.get('127.0.0.1', at, '/which');
        final response = await request.close();
        final body = await utf8.decodeStream(response);
        return (jsonDecode(body) as Map<String, Object?>)['pid'] as int?;
      }().timeout(const Duration(seconds: 10));
    } on OSError {
      // No IOException: macOS says so of a connection that was reset.
      return null;
    } on SocketException {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<int> stop() {
    process.kill(ProcessSignal.sigterm);
    return exit();
  }

  Future<int> exit() async {
    final code = await process.exitCode.timeout(
      const Duration(seconds: 60),
      onTimeout: () => fail('still running:\n$log'),
    );
    await Future.wait(_read);
    return code;
  }

  Future<void> kill() async {
    if (!_exited) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      // The children leave once they see the parent gone.
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    // A busy one does not see it.
    for (var i = 0; i < 3; i++) {
      for (final child in boots(i)) {
        if (_runs(child)) {
          Process.killPid(child, ProcessSignal.sigkill);
        }
      }
    }
    await deleteTempDirectory(directory);
  }
}
