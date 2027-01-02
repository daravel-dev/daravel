@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../../daravel/test/support/side_by_side.dart';
import '../../daravel/test/support/temp_directory.dart';
import 'fixtures/abandoned_job_in.dart' as fixture;

/// `fixtures/abandoned_job_in.dart`, compiled once: the compiler takes most of
/// the time of a run.
late String _program;

/// A command of a project's CLI in a process of its own, with a job that ran
/// past its timeout and whose handler goes on: Dart cannot stop it, and the
/// process must not wait for it.
void main() {
  late Directory compiledTo;
  setUpAll(() async {
    compiledTo = Directory.systemTemp.createTempSync('daravel_job_');
    _program = p.join(compiledTo.path, 'abandoned_job_in.dill');
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      p.absolute('test', 'fixtures', 'abandoned_job_in.dart'),
      '-o',
      _program,
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
  });
  tearDownAll(() => compiledTo.deleteSync(recursive: true));

  sideBySide('a process with an abandoned job', atOnce: 6, processes);
}

void processes(Cases cases) {
  final Cases(:test, :long, :setUp) = cases;
  late Directory folder;
  setUp(() {
    folder = Directory.systemTemp.createTempSync('daravel_job_');
    addTearDown(() => deleteTempDirectory(folder));
  });

  /// Runs [command] with [job] on the queue; [onLine] sees each line of the
  /// output. Fails when the process does not end.
  Future<(int, List<String>)> run(
    String job,
    List<String> command, {
    void Function(Process process, String line)? onLine,
    Duration limit = const Duration(seconds: 25),
  }) async {
    final process = await Process.start(Platform.resolvedExecutable, [
      _program,
      folder.path,
      job,
      ...command,
    ]);
    final output = <String>[];
    final started = Completer<void>();
    final read = [
      for (final from in [process.stdout, process.stderr])
        from.transform(utf8.decoder).transform(const LineSplitter()).listen((
          line,
        ) {
          output.add(line);
          if (line == 'started') {
            started.complete();
          }
          onLine?.call(process, line);
        }).asFuture<void>(),
    ];
    try {
      await started.future.timeout(const Duration(minutes: 2));
      final code = await process.exitCode.timeout(limit);
      await Future.wait(read);
      return (code, output);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      fail('still running:\n${output.join('\n')}');
    }
  }

  for (final (reason, arguments, code) in [
    ('--stop-when-empty', ['--stop-when-empty'], 0),
    ('--once', ['--once'], 0),
    ('--max-jobs', ['--max-jobs=1'], 0),
    ('--max-time', ['--max-time=2', '--sleep=1'], 0),
    ('--memory', ['--memory=1'], 12),
  ]) {
    test(
      'queue:work ended by $reason ends its process',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        final (exit, output) = await run('hang', ['queue:work', ...arguments]);
        expect(exit, code, reason: output.join('\n'));
        expect(
          output,
          containsAllInOrder(['handling', 'Processed 1 job(s).', 'closed']),
        );
      },
    );
  }

  test(
    'queue:work ended by SIGTERM ends its process',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (exit, output) = await run(
        'hang',
        ['queue:work', '--sleep=1'],
        onLine: (process, line) {
          if (line == 'handling') {
            process.kill();
          }
        },
      );
      expect(exit, 0, reason: output.join('\n'));
      expect(output, containsAllInOrder(['Processed 1 job(s).', 'closed']));
    },
  );

  test(
    'a job released past its timeout still ends the worker with 1',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (exit, output) = await run('again', ['queue:work', '--sleep=1']);
      expect(exit, 1, reason: output.join('\n'));
      expect(output, containsAllInOrder(['Processed 1 job(s).', 'closed']));
    },
  );

  for (final (job, code) in [('hang', 0), ('again', 1)]) {
    test(
      'a worker run by a command leaves the process to it (the worker '
      'returns $code), and the process ends with that command',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        final (exit, output) = await run(job, ['outer']);
        expect(exit, 3, reason: output.join('\n'));
        expect(output, contains('the worker returned $code'));
      },
    );
  }

  test(
    'a worker run by schedule:run leaves the process to it: the run ends '
    'with its other tasks',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (exit, output) = await run('hang', ['schedule:run']);
      expect(exit, 0, reason: output.join('\n'));
      expect(
        output,
        contains(allOf(contains('Running [queue:work'), contains('DONE'))),
      );
    },
  );

  for (final (command, job, how) in [
    ('schedule:run', 'again', ''),
    ('schedule:run', 'limit', ', also past its --memory'),
    ('schedule:run', 'throws', ', also when its shutdown fails'),
    ('schedule:run', 'background', ', also in the background'),
    ('schedule:work', 'again', ''),
  ]) {
    (command == 'schedule:work' ? long : test)(
      '$command ends with 1 when its worker released a job whose handler '
      'still runs$how: after the other tasks of the minute, and before '
      'anything can take the retry',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        // schedule:work stays until the minute is over.
        final (exit, output) = await run(job, [
          command,
        ], limit: const Duration(seconds: 90));
        final log = output.join('\n');
        expect(exit, 1, reason: log);
        expect(output.where((line) => line == 'handling'), hasLength(1));
        expect(log, contains('attempt 1 failed; retrying in 120s'));
        if (job != 'background') {
          // The second worker of the minute.
          expect(log, contains('no job is taken'));
        }
        expect(output, contains('other done'), reason: log);
        final told = output.where((line) => line.contains('Its next try'));
        expect(told, hasLength(1), reason: log);
        expect(
          told.single,
          allOf(
            contains('$command ends with exit code 1'),
            contains('Run queue:work in a process of its own'),
            contains('waits 2 minutes'),
          ),
        );
      },
    );
  }

  test(
    'queue:work ends with 1 when such a job cannot be released: it would take '
    'the job again itself, beside the handler',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (exit, output) = await run('unreleased', ['queue:work']);
      final log = output.join('\n');
      expect(exit, 1, reason: log);
      expect(output.where((line) => line == 'handling'), hasLength(1));
      expect(output, contains('closed'), reason: log);
      expect(log, contains('no store'));
      expect(log, contains('the worker stops for a restart'));
    },
  );

  for (final command in ['schedule:run', 'schedule:work']) {
    (command == 'schedule:work' ? long : test)(
      '$command ends within the time the retry waits, however long '
      'SHUTDOWN_TIMEOUT is; an error the handler gets from the closed pools '
      'does not touch its job',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        final sinceReleased = Stopwatch(), sinceLastStep = Stopwatch();
        final (exit, output) = await run(
          'queries',
          [command],
          onLine: (_, line) {
            if (line == 'job released') {
              sinceReleased.start();
            } else if (line == 'the last step begins') {
              sinceLastStep.start();
            }
          },
          limit: const Duration(seconds: 115),
        );
        final log = output.join('\n');
        expect(exit, 1, reason: log);
        expect(sinceReleased.elapsed, lessThan(const Duration(minutes: 2)));
        // The last step of the scheduler's shutdown would take thirty here.
        expect(output, contains('the last step begins'), reason: log);
        expect(
          sinceLastStep.elapsed,
          lessThan(const Duration(seconds: 15)),
          reason: log,
        );
        expect(log, contains('the application has shut down'));
        expect(
          output.where((line) => line == 'attempt failed'),
          hasLength(1),
          reason: 'of the timeout, not of that error\n$log',
        );
        expect(output, contains('job released'), reason: log);
        expect(output, isNot(contains('job failed')), reason: log);
        expect(output, isNot(contains('job deleted')), reason: log);
      },
    );
  }

  for (final command in ['schedule:run', 'schedule:work']) {
    (command == 'schedule:work' ? long : test)(
      '$command ends at once with 1 when such a job cannot be released: its '
      'reservation could end before the handler',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        final (exit, output) = await run('unreleased', [command]);
        final log = output.join('\n');
        expect(exit, 1, reason: log);
        expect(output.where((line) => line == 'handling'), hasLength(1));
        expect(output, isNot(contains('other done')), reason: log);
        expect(log, contains('could not be released'));
      },
    );
  }

  test(
    'schedule:run releases the overlap lock of its worker before it ends so: '
    'the next one takes the task',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      for (var i = 0; i < 2; i++) {
        final (exit, output) = await run('locked', ['schedule:run']);
        expect(exit, 1, reason: output.join('\n'));
        expect(
          output.where((line) => line == 'handling'),
          hasLength(1),
          reason: 'run ${i + 1}:\n${output.join('\n')}',
        );
      }
    },
  );

  for (final (job, command, code) in [
    ('hang', ['queue:work', '--once'], 0),
    ('again', ['queue:work', '--once'], 1),
    ('again', ['schedule:run'], 1),
  ]) {
    test(
      '${command.first} in an isolate returns $code: the program around it '
      'goes on',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        final (exit, output) = await run(job, ['isolate', ...command]);
        expect(exit, 7, reason: output.join('\n'));
        expect(output, contains('the isolate returned $code'));
        expect(
          output.where((line) => line.contains('may run beside')),
          hasLength(code),
        );
      },
    );
  }

  test(
    'a command that ran such a job inline ends its process',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final (exit, output) = await run('none', ['hang-inline']);
      expect(exit, 5, reason: output.join('\n'));
      expect(output, containsAllInOrder(['gave up', 'closed']));
    },
  );

  // Its exit code is that of this process.
  cases.alone(
    'in a test the command returns: the run of the tests goes on',
    () async {
      addTearDown(() => exitCode = 0);
      await fixture.main([folder.path, 'none', 'hang-inline']);
      expect(exitCode, 5);
    },
  );
}
