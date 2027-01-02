@TestOn('!windows')
// The program is compiled once, half a minute on a busy machine.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/compiled_program.dart';
import '../support/side_by_side.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// A stop asked for while the server still boots (#1037): what had booted is
/// released, within SHUTDOWN_TIMEOUT, and the process ends as after any
/// other stop (fixtures/boot_stop_server.dart).
void main() => stopWhileBooting(
  p.join('test', 'server', 'fixtures', 'boot_stop_server.dart'),
);

/// The tests, of the server [script] runs with [environment] added, for
/// the engine `package:daravel_native` runs them on (#762), which [build]s its
/// program with its library.
void stopWhileBooting(
  String script, {
  Map<String, String> environment = const {},
  BuildProgram build = kernelProgram,
}) {
  late Directory programs;
  late List<String> program;

  setUpAll(() async {
    programs = await Directory.systemTemp.createTemp('daravel_boot_stop_');
    program = await build(script, programs);
  });
  tearDownAll(() => deleteTempDirectory(programs));

  sideBySide(
    'a stop while the server boots',
    atOnce: 5,
    limit: const Duration(minutes: 3),
    (cases) => _booting(cases, () => program, environment),
  );
}

void _booting(
  Cases cases,
  List<String> Function() program,
  Map<String, String> added,
) {
  final Cases(:test) = cases;

  Future<_Booting> start(
    Map<String, String> environment, {
    bool nohup = false,
  }) async {
    final directory = await Directory.systemTemp.createTemp('daravel_boot_');
    addTearDown(() => directory.delete(recursive: true));
    final process = await Process.start(
      nohup ? 'nohup' : program().first,
      nohup ? program() : program().sublist(1),
      environment: {
        'SERVED_DIRECTORY': directory.path,
        'APP_HOST': '127.0.0.1',
        'APP_PORT': '${await freePort()}',
        'APP_ISOLATES': '1',
        'BOOT_TAKES': '1500',
        // The children of APP_PROCESSES may take long to start.
        'SERVER_READY_TIMEOUT': '180s',
        ...added,
        ...environment,
      },
    );
    final booting = _Booting(process);
    addTearDown(booting.kill);
    return booting;
  }

  for (final by in ['serveWith', 'alone']) {
    test(
      'SIGTERM while the application boots releases what had booted ($by)',
      timeout: const Timeout(Duration(minutes: 6)),
      () async {
        final server = await start({'BOOT_SERVE': by});
        await server.seen('booting main');
        server.process.kill(ProcessSignal.sigterm);
        expect(await server.exit(), 0, reason: server.log);
        expect(server.output, contains('down main'), reason: server.log);
        expect(server.output, contains('served'), reason: server.log);
        expect(server.log, isNot(contains('Unhandled exception')));
        expect(server.log, isNot(contains('listening on')));
      },
    );
  }

  // What a process gets when its terminal goes away.
  final onlyLinux = Platform.isLinux
      ? null
      : 'only Linux tells whether the signal is ignored';

  test(
    'SIGHUP while the application boots releases what had booted',
    timeout: const Timeout(Duration(minutes: 6)),
    skip: onlyLinux,
    () async {
      final server = await start(const {});
      await server.seen('booting main');
      server.process.kill(ProcessSignal.sighup);
      expect(await server.exit(), 0, reason: server.log);
      expect(server.output, contains('down main'), reason: server.log);
      expect(server.log, isNot(contains('listening on')));
    },
  );

  for (final isolates in ['1', '2']) {
    test(
      'SIGHUP stops a server that runs as SIGTERM does ($isolates isolates)',
      timeout: const Timeout(Duration(minutes: 6)),
      skip: onlyLinux,
      () async {
        final server = await start({
          'APP_ISOLATES': isolates,
          'BOOT_TAKES': '1',
        });
        await server.logged('listening on');
        server.process.kill(ProcessSignal.sighup);
        expect(await server.exit(), 0, reason: server.log);
        expect(server.log, contains('Received SIGHUP'), reason: server.log);
        expect(server.output, contains('served'), reason: server.log);
      },
    );

    test(
      'a server under nohup outlives SIGHUP ($isolates isolates)',
      timeout: const Timeout(Duration(minutes: 6)),
      skip: onlyLinux,
      () async {
        final server = await start({
          'APP_ISOLATES': isolates,
          'BOOT_TAKES': '1',
        }, nohup: true);
        await server.logged('listening on');
        server.process.kill(ProcessSignal.sighup);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(server.log, isNot(contains('Received SIGHUP')));
        server.process.kill(ProcessSignal.sigterm);
        expect(await server.exit(), 0, reason: server.log);
        expect(server.log, contains('Received SIGTERM'), reason: server.log);
      },
    );
  }

  test(
    'a boot that never ends holds a stop for SHUTDOWN_TIMEOUT, no longer',
    timeout: const Timeout(Duration(minutes: 6)),
    () async {
      final server = await start(const {
        'BOOT_TAKES': 'forever',
        'SHUTDOWN_TIMEOUT': '2s',
      });
      await server.seen('booting main');
      final watch = Stopwatch()..start();
      server.process.kill(ProcessSignal.sigterm);
      expect(await server.exit(), 0, reason: server.log);
      expect(watch.elapsed, greaterThan(const Duration(seconds: 1)));
      expect(server.log, contains('did not end within'), reason: server.log);
    },
  );

  // The log closes last, once the time is over, while the boot still runs.
  for (final (then, said) in [
    ('works', null),
    ('fails', 'the log handler failed'),
    ('fails elsewhere', 'the work of the handler failed'),
    ('strays', 'nothing waits for this'),
    ('strays and hangs', 'nothing waits for this'),
    ('hangs', null),
  ]) {
    for (final by in ['serveWith', 'alone']) {
      test(
        'a boot longer than SHUTDOWN_TIMEOUT ends with 0 and writes the log, '
        'with a handler that $then ($by)',
        timeout: const Timeout(Duration(minutes: 6)),
        () async {
          final server = await start({
            'BOOT_SERVE': by,
            'BOOT_TAKES': 'forever',
            'BOOT_LOG': then,
            'SHUTDOWN_TIMEOUT': '1s',
          });
          await server.seen('booting main');
          server.process.kill(ProcessSignal.sigterm);
          expect(await server.exit(), 0, reason: server.log);
          final kept = server.output.where((l) => l.startsWith('kept for'));
          expect(kept, [
            allOf(
              startsWith('kept for Boot stop: '),
              contains('Received SIGTERM while starting'),
              contains('did not end within'),
            ),
          ], reason: server.log);
          expect(server.log, isNot(contains('Unhandled exception')));
          if (said != null) {
            expect(server.log, contains(said));
          }
        },
      );
    }
  }

  for (final (then, said) in [
    ('works late', 'written late'),
    ('fails late', 'the log handler failed late'),
  ]) {
    test(
      'a log that is closing when SHUTDOWN_TIMEOUT is over has a second more, '
      'with a handler that $then',
      timeout: const Timeout(Duration(minutes: 6)),
      () async {
        final server = await start({
          'BOOT_TAKES': '500',
          'BOOT_LOG': then,
          'SHUTDOWN_TIMEOUT': '3s',
        });
        await server.seen('booting main');
        server.process.kill(ProcessSignal.sigterm);
        expect(await server.exit(), 0, reason: server.log);
        expect(server.log, contains('did not end within'));
        expect(server.log, contains(said));
        expect(server.log, isNot(contains('Unhandled exception')));
      },
    );
  }

  test(
    'a log that is closing when SHUTDOWN_TIMEOUT is over is not closed twice',
    timeout: const Timeout(Duration(minutes: 6)),
    () async {
      final server = await start(const {
        'BOOT_TAKES': '500',
        'BOOT_LOG': 'hangs',
        'SHUTDOWN_TIMEOUT': '3s',
      });
      await server.seen('booting main');
      server.process.kill(ProcessSignal.sigterm);
      expect(await server.exit(), 0, reason: server.log);
      expect(server.output, contains('down main'), reason: server.log);
      final kept = server.output.where((l) => l.startsWith('kept for'));
      expect(kept, hasLength(1), reason: server.log);
      expect(server.log, contains('did not end within'), reason: server.log);
      expect(server.log, isNot(contains('While the process exits')));
      expect(server.log, isNot(contains('Unhandled exception')));
    },
  );

  // Its bound leaves a second and a half.
  cases.alone(
    'a timer that a provider left does not keep the process running after a '
    'stop during the boot',
    timeout: const Timeout(Duration(minutes: 6)),
    () async {
      final server = await start(const {
        'BOOT_LEAVES_TIMER': '1',
        'SHUTDOWN_TIMEOUT': '3s',
      });
      await server.seen('booting main');
      final watch = Stopwatch()..start();
      server.process.kill(ProcessSignal.sigterm);
      expect(await server.exit(), 0, reason: server.log);
      // SHUTDOWN_TIMEOUT and two seconds, from the signal on.
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 6500)));
      expect(server.output, contains('served'), reason: server.log);
      expect(server.log, contains('its process still runs'));
    },
  );

  test(
    'SIGTERM while the worker isolates boot releases them, before the '
    'shutdown timeout',
    timeout: const Timeout(Duration(minutes: 6)),
    () async {
      final server = await start(const {
        'APP_ISOLATES': '2',
        'BOOT_SLOW': 'worker',
        'SHUTDOWN_TIMEOUT': '60s',
      });
      await server.seen('booting daravel-worker-0');
      await server.seen('booting daravel-worker-1');
      server.process.kill(ProcessSignal.sigterm);
      expect(await server.exit(), 0, reason: server.log);
      expect(server.output, contains('down daravel-worker-0'));
      expect(server.output, contains('down daravel-worker-1'));
      expect(server.output, contains('served'), reason: server.log);
      expect(server.log, isNot(contains('Unhandled exception')));
      expect(server.log, isNot(contains('Killing worker')));
    },
  );

  test(
    'a worker isolate whose boot never ends is killed at the stop, which is '
    'no failure',
    timeout: const Timeout(Duration(minutes: 6)),
    () async {
      final server = await start(const {
        'APP_ISOLATES': '2',
        'BOOT_SLOW': 'worker',
        'BOOT_TAKES': 'forever',
        'SHUTDOWN_TIMEOUT': '1s',
      });
      await server.seen('booting daravel-worker-0');
      server.process.kill(ProcessSignal.sigterm);
      expect(await server.exit(), 0, reason: server.log);
      expect(server.log, contains('Killing worker 0'), reason: server.log);
      expect(server.output, contains('served'), reason: server.log);
      expect(server.log, isNot(contains('Unhandled exception')));
    },
  );

  test(
    'SIGTERM while the processes of APP_PROCESSES boot releases them',
    timeout: const Timeout(Duration(minutes: 6)),
    () async {
      final server = await start(const {
        'APP_PROCESSES': '2',
        'BOOT_SLOW': 'worker',
      });
      await server.seen('booting process-0');
      await server.seen('booting process-1');
      server.process.kill(ProcessSignal.sigterm);
      expect(await server.exit(), 0, reason: server.log);
      expect(server.output, contains('down process-0'), reason: server.log);
      expect(server.output, contains('down process-1'), reason: server.log);
      expect(server.log, isNot(contains('Unhandled exception')));
    },
  );

  test(
    'an embedded worker that nothing registered is refused before the '
    'processes of APP_PROCESSES start',
    timeout: const Timeout(Duration(minutes: 6)),
    () async {
      final server = await start(const {
        'APP_PROCESSES': '2',
        'SERVER_EMBED_WORKERS': 'nobody',
      });
      expect(await server.exit(), isNot(0), reason: server.log);
      expect(server.log, contains('Unknown embedded worker [nobody]'));
      expect('Unknown embedded worker'.allMatches(server.log), hasLength(1));
    },
  );

  test(
    'a child whose supervisor dies while it boots does not go on without it',
    timeout: const Timeout(Duration(minutes: 6)),
    () async {
      final server = await start(const {
        'DARAVEL_PROCESS_WATCH_PARENT': 'stdin',
        'DARAVEL_PROCESS_INDEX': '0',
        'BOOT_SLOW': 'worker',
      });
      await server.seen('booting process-0');
      unawaited(server.process.stdin.close());
      expect(await server.exit(), 0, reason: server.log);
      expect(server.output, contains('down process-0'), reason: server.log);
      expect(server.log, isNot(contains('listening on')), reason: server.log);

      // Its boot hangs: it ends all the same.
      final hangs = await start(const {
        'DARAVEL_PROCESS_WATCH_PARENT': 'stdin',
        'DARAVEL_PROCESS_INDEX': '0',
        'BOOT_SLOW': 'worker',
        'BOOT_TAKES': 'forever',
        'SHUTDOWN_TIMEOUT': '1s',
      });
      await hangs.seen('booting process-0');
      unawaited(hangs.process.stdin.close());
      expect(await hangs.exit(), 0, reason: hangs.log);
    },
  );
}

final class _Booting {
  _Booting(this.process) {
    for (final stream in [process.stdout, process.stderr]) {
      _read.add(
        stream.transform(utf8.decoder).transform(const LineSplitter()).listen((
          line,
        ) {
          output.add(line);
          _lines.add(line);
        }).asFuture<void>(),
      );
    }
    unawaited(process.exitCode.then((_) => _exited = true));
  }

  final Process process;
  final List<String> output = [];
  final StreamController<String> _lines = StreamController.broadcast();
  final List<Future<void>> _read = [];
  bool _exited = false;

  String get log => output.join('\n');

  Future<void> seen(String line) async {
    if (output.contains(line)) {
      return;
    }
    await _lines.stream
        .firstWhere((seen) => seen == line)
        .timeout(
          const Duration(minutes: 3),
          onTimeout: () => fail('no "$line":\n$log'),
        );
  }

  /// Waits for a line with [part] in it.
  Future<void> logged(String part) async {
    if (!log.contains(part)) {
      await _lines.stream
          .firstWhere((seen) => seen.contains(part))
          .timeout(
            const Duration(minutes: 3),
            onTimeout: () => fail('no "$part":\n$log'),
          );
    }
  }

  Future<int> exit() async {
    final code = await process.exitCode.timeout(
      const Duration(seconds: 50),
      onTimeout: () => fail('still running:\n$log'),
    );
    await Future.wait(_read);
    return code;
  }

  Future<void> kill() async {
    if (!_exited) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
  }
}
