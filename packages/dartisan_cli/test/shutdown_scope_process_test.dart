@TestOn('!windows')
// The program is compiled once, half a minute on a busy machine.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../../daravel/test/support/compiled_program.dart';
import '../../daravel/test/support/side_by_side.dart';
import '../../daravel/test/support/temp_directory.dart';

/// `fixtures/shutdown_scope_in.dart`, compiled once: from source each process
/// compiles Daravel anew.
late String _program;

/// A command of a project's CLI with `trapStopSignals`, in a process of
/// its own: what a stop signal does to it.
void main() {
  late Directory compiledTo;
  setUpAll(() async {
    compiledTo = Directory.systemTemp.createTempSync('daravel_scope_');
    _program = await compileProgram(
      p.join('test', 'fixtures', 'shutdown_scope_in.dart'),
      compiledTo,
    );
  });
  tearDownAll(() => deleteTempDirectory(compiledTo));

  sideBySide('a command and a stop signal', atOnce: 6, processes);
}

void processes(Cases cases) {
  final Cases(:test) = cases;

  /// Starts `work` with [arguments] and waits until its periodic task
  /// has run.
  Future<(Process, List<String>)> start({
    String command = 'work',
    List<String> arguments = const [],
    String timeout = '10s',
    String readyLine = 'ready',
  }) async {
    final process = await Process.start(
      Platform.resolvedExecutable,
      [_program, command, ...arguments],
      environment: {'SHUTDOWN_TIMEOUT': timeout},
    );
    int? exited;
    unawaited(process.exitCode.then((code) => exited = code));
    addTearDown(() async {
      // Not once it has exited: its pid may belong to another process.
      if (exited == null) {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode.timeout(const Duration(seconds: 20));
      }
    });
    final output = <String>[];
    final ready = Completer<void>();
    void line(String line) {
      output.add(line);
      if (line == readyLine && !ready.isCompleted) {
        ready.complete();
      }
    }

    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(line);
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(line);
    await ready.future.timeout(
      const Duration(minutes: 2),
      onTimeout: () => fail('not ready:\n${output.join('\n')}'),
    );
    return (process, output);
  }

  Future<int> exitOf(Process process, List<String> output) =>
      process.exitCode.timeout(
        const Duration(seconds: 20),
        onTimeout: () => fail('still running:\n${output.join('\n')}'),
      );

  for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigint]) {
    test(
      'on $signal the command ends, the request in flight finishes, then '
      'the application closes and the process exits 0',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        final (process, output) = await start();
        process.kill(signal);
        final code = await exitOf(process, output);
        expect(code, 0, reason: output.join('\n'));
        final order = output
            .where((l) => ['stopping', 'request done', 'closed'].contains(l))
            .toList();
        expect(order, ['stopping', 'request done', 'closed']);
      },
    );
  }

  test(
    'work still running at SHUTDOWN_TIMEOUT is abandoned: the application '
    'closes and the process exits 1 at once',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (process, output) = await start(
        arguments: ['--hang'],
        timeout: '1s',
      );
      process.kill(ProcessSignal.sigterm);
      final code = await exitOf(process, output);
      expect(code, 1, reason: output.join('\n'));
      expect(output, contains('closed'));
    },
  );

  test(
    'a command that goes on after the signal is abandoned at '
    'SHUTDOWN_TIMEOUT too',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (process, output) = await start(
        arguments: ['--ignore-stop'],
        timeout: '1s',
      );
      process.kill(ProcessSignal.sigterm);
      final code = await exitOf(process, output);
      expect(code, 1, reason: output.join('\n'));
      expect(output, containsAllInOrder(['request done', 'closed']));
    },
  );

  test(
    'a first signal during the drain after the command returned still '
    'drains',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (process, output) = await start(
        arguments: ['--return-early'],
        readyLine: 'draining',
      );
      process.kill(ProcessSignal.sigterm);
      final code = await exitOf(process, output);
      expect(code, 0, reason: output.join('\n'));
      expect(output, containsAllInOrder(['work done', 'closed']));
    },
  );

  test(
    'withApp without trapStopSignals leaves the signals alone: SIGTERM '
    'ends the process at once',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (process, output) = await start(command: 'plain');
      process.kill(ProcessSignal.sigterm);
      expect(await exitOf(process, output), -15, reason: output.join('\n'));
    },
  );

  test(
    'a trapping withApp stops watching the signals when it ends',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (process, output) = await start(command: 'trap-then-wait');
      process.kill(ProcessSignal.sigterm);
      expect(await exitOf(process, output), -15, reason: output.join('\n'));
    },
  );

  test(
    'a second signal abandons the drain at once',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (process, output) = await start(
        arguments: ['--hang'],
        timeout: '600s',
      );
      process.kill(ProcessSignal.sigterm);
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (!output.contains('stopping')) {
        if (DateTime.now().isAfter(deadline)) {
          fail('did not stop:\n${output.join('\n')}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      process.kill(ProcessSignal.sigterm);
      final code = await exitOf(process, output);
      expect(code, 1, reason: output.join('\n'));
      expect(output, contains('closed'));
    },
  );
}
