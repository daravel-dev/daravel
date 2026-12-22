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

/// Swaps (`SIGHUP`) with real processes
/// (fixtures/clustered_swap_server.dart): to a release whose `.env` a cold
/// start refuses with `APP_CLUSTERED=true`, which only the new processes
/// read, and in an environment with a proxy.
void main() {
  test(
    'a swap asks the new processes themselves, not HTTP_PROXY',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      // Bound and closed again: nothing listens there.
      final closed = await ServerSocket.bind('127.0.0.1', 0);
      final proxy = 'http://127.0.0.1:${closed.port}';
      await closed.close();
      final server = await _Server.start({
        'SERVED_HOST': '0.0.0.0',
        for (final name in ['HTTP_PROXY', 'http_proxy']) name: proxy,
        for (final name in ['NO_PROXY', 'no_proxy']) name: 'localhost',
      });
      server.process.kill(ProcessSignal.sighup);
      expect(
        await server.logged(['Swapped to generation', 'Swap rolled back']),
        'Swapped to generation',
        reason: server.output.join('\n'),
      );
      server.process.kill(ProcessSignal.sigterm);
      expect(
        await server.process.exitCode.timeout(const Duration(seconds: 30)),
        0,
      );
    },
  );

  test(
    'a swap to stores that APP_CLUSTERED=true refuses is rolled back',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final server = await _Server.start(const {});
      server.configure(limiter: 'file');
      server.process.kill(ProcessSignal.sighup);
      expect(
        await server.logged(['Swapped to generation', 'Swap rolled back']),
        'Swap rolled back',
        reason: server.output.join('\n'),
      );
      // Why, for who reads the log.
      expect(
        server.output.join('\n'),
        allOf(contains('APP_CLUSTERED=true'), contains('CACHE_LIMITER=file')),
      );

      // The old generation serves on, and a release that is right takes over.
      server.configure(limiter: 'database');
      server.process.kill(ProcessSignal.sighup);
      await server.logged(['Swapped to generation 1']);
      server.process.kill(ProcessSignal.sigterm);
      expect(
        await server.process.exitCode.timeout(const Duration(seconds: 30)),
        0,
      );
    },
  );
}

/// The fixture, running, with what it printed.
final class _Server {
  _Server._(this._directory);

  /// Starts it with [environment] added, and returns once its processes
  /// listen.
  static Future<_Server> start(Map<String, String> environment) async {
    final directory = await Directory.systemTemp.createTemp('daravel_swap_');
    addTearDown(() => deleteTempDirectory(directory));
    final server = _Server._(directory)..configure(limiter: 'database');
    final program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'clustered_swap_server.dart'),
      directory,
    );
    final process = server.process = await Process.start(
      Platform.resolvedExecutable,
      [program, '${await _freePorts()}'],
      environment: {'SERVED_DIRECTORY': directory.path, ...environment},
    );
    for (final stream in [process.stdout, process.stderr]) {
      stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(server.output.add);
    }
    unawaited(process.exitCode.then((code) => server._code = code));
    addTearDown(() async {
      if (server._code == null) {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode.timeout(const Duration(seconds: 20));
      }
    });
    await server.logged(['processes listening']);
    return server;
  }

  final Directory _directory;
  late final Process process;
  final List<String> output = [];
  int? _code;

  /// Writes the `.env` that the processes started from now on read.
  void configure({required String limiter}) =>
      File(p.join(_directory.path, '.env')).writeAsStringSync('''
APP_ENV=production
APP_KEY=base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
APP_CLUSTERED=true
APP_ISOLATES=1
DB_CONNECTION=sqlite
DB_DATABASE=${p.join(_directory.path, 'db.sqlite')}
LOG_CHANNEL=console
CACHE_STORE=database
CACHE_LIMITER=$limiter
QUEUE_UNIQUE_LOCK_STORE=database
SERVER_READY_TIMEOUT=60s
SHUTDOWN_TIMEOUT=10s
''');

  /// The first of [texts] that is logged.
  Future<String> logged(List<String> texts) async {
    final waited = Stopwatch()..start();
    while (true) {
      for (final text in texts) {
        if (output.any((line) => line.contains(text))) {
          return text;
        }
      }
      if (_code != null || waited.elapsed > const Duration(minutes: 3)) {
        fail('no $texts, exit code $_code:\n${output.join('\n')}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}

/// The first of four free consecutive ports, below the ephemeral ranges: two
/// banks of two processes.
Future<int> _freePorts() async {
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
