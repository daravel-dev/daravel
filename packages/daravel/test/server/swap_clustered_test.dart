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

/// A swap (`SIGHUP`) to a release whose `.env` a cold start refuses with
/// `APP_CLUSTERED=true`, with real processes
/// (fixtures/clustered_swap_server.dart). The supervisor checked the `.env`
/// it was started with; only the new processes read the new one.
void main() {
  test(
    'a swap to stores that APP_CLUSTERED=true refuses is rolled back',
    timeout: const Timeout(Duration(minutes: 8)),
    () async {
      final directory = await Directory.systemTemp.createTemp('daravel_swap_');
      addTearDown(() => deleteTempDirectory(directory));
      void configure({required String limiter}) =>
          File(p.join(directory.path, '.env')).writeAsStringSync('''
APP_ENV=production
APP_KEY=base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
APP_CLUSTERED=true
APP_ISOLATES=1
DB_CONNECTION=sqlite
DB_DATABASE=${p.join(directory.path, 'db.sqlite')}
LOG_CHANNEL=console
CACHE_STORE=database
CACHE_LIMITER=$limiter
QUEUE_UNIQUE_LOCK_STORE=database
SERVER_READY_TIMEOUT=60s
SHUTDOWN_TIMEOUT=10s
''');
      configure(limiter: 'database');
      final program = await compileProgram(
        p.join('test', 'server', 'fixtures', 'clustered_swap_server.dart'),
        directory,
      );
      final port = await _freePorts();
      final server = await Process.start(
        Platform.resolvedExecutable,
        [program, '$port'],
        environment: {'SERVED_DIRECTORY': directory.path},
      );
      final output = <String>[];
      for (final stream in [server.stdout, server.stderr]) {
        stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(output.add);
      }
      int? code;
      unawaited(server.exitCode.then((value) => code = value));
      addTearDown(() async {
        if (code == null) {
          server.kill(ProcessSignal.sigkill);
          await server.exitCode.timeout(const Duration(seconds: 20));
        }
      });

      /// The first of [texts] that is logged.
      Future<String> logged(List<String> texts) async {
        final waited = Stopwatch()..start();
        while (true) {
          for (final text in texts) {
            if (output.any((line) => line.contains(text))) {
              return text;
            }
          }
          if (code != null || waited.elapsed > const Duration(minutes: 3)) {
            fail('no $texts, exit code $code:\n${output.join('\n')}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      await logged(['processes listening']);
      configure(limiter: 'file');
      server.kill(ProcessSignal.sighup);
      expect(
        await logged(['Swapped to generation', 'Swap rolled back']),
        'Swap rolled back',
        reason: output.join('\n'),
      );
      // Why, for who reads the log.
      expect(
        output.join('\n'),
        allOf(contains('APP_CLUSTERED=true'), contains('CACHE_LIMITER=file')),
      );

      // The old generation serves on, and a release that is right takes over.
      configure(limiter: 'database');
      server.kill(ProcessSignal.sighup);
      await logged(['Swapped to generation 1']);
      server.kill(ProcessSignal.sigterm);
      expect(await server.exitCode.timeout(const Duration(seconds: 30)), 0);
    },
  );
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
