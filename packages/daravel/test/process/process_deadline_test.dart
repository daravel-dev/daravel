@TestOn('!windows')
library;

import 'dart:async';
import 'dart:io' as io;

import 'package:daravel/process.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

// Process.run with commands that do not read their input, do not write
// UTF-8, or leave something behind that holds their output open.
void main() {
  List<String> sh(String script) => ['sh', '-c', script];

  /// [body] with the errors nobody handles.
  Future<List<Object>> unhandled(Future<void> Function() body) async {
    final errors = <Object>[];
    final done = Completer<void>();
    unawaited(
      runZonedGuarded(() async {
        await body();
        // An error of a stream nobody listens to any more would come now.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        done.complete();
      }, (error, _) => errors.add(error)),
    );
    await done.future;
    return errors;
  }

  bool running(int pid) =>
      io.Process.runSync('kill', ['-0', '$pid']).exitCode == 0;

  test('the timeout covers an input the command does not read', () async {
    final watch = Stopwatch()..start();
    await expectLater(
      Process.run(
        ['sleep', '30'],
        input: 'x' * 1000000,
        timeout: const Duration(seconds: 1),
      ),
      throwsA(isA<ProcessTimedOutException>()),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('input is written while the command answers', () async {
    // More than a pipe holds in both directions.
    final text = 'line of text\n' * 100000;
    final result = await Process.run(['cat'], input: text);
    expect(result.output == text, isTrue);
  });

  test('output that is not UTF-8 is replaced, not an error', () async {
    late ProcessResultData result;
    final errors = await unhandled(() async {
      result = await Process.run(sh(r"printf 'a\377b'; printf '\303' >&2"));
    });
    expect(errors, isEmpty);
    expect(result.exitCode, 0);
    expect(result.output, 'a\uFFFDb');
    expect(result.errorOutput, '\uFFFD');
  });

  test('pipe hands bytes on as they are', () async {
    final result = await Process.pipe([
      sh(r"printf '\377\000\376'"),
      ['od', '-An', '-tx1'],
    ]);
    // macOS prints more spaces between them.
    expect(result.output.trim().split(RegExp(r'\s+')), ['ff', '00', 'fe']);
  });

  test('an error of onOutput ends the command and the call', () async {
    final dir = io.Directory.systemTemp.createTempSync('daravel_process');
    addTearDown(() => deleteTempDirectory(dir));
    final errors = await unhandled(() async {
      await expectLater(
        Process.run(
          sh('echo \$\$ > ${dir.path}/pid; echo out; exec sleep 30'),
          onOutput: (_, _) => throw const FormatException('mine'),
        ),
        throwsA(isA<FormatException>()),
      );
    });
    expect(errors, isEmpty);
    final pid = int.parse(io.File('${dir.path}/pid').readAsStringSync().trim());
    expect(running(pid), isFalse);
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('a process left in the background does not hold the call', () async {
    final watch = Stopwatch()..start();
    final result = await Process.run(
      sh(r'sleep 20 & echo $!; exit 3'),
      timeout: null,
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
    expect(result.exitCode, 3);
    final pid = int.parse(result.output.trim());
    expect(running(pid), isTrue, reason: 'it is left alone');
    io.Process.killPid(pid);
  });

  test('one that keeps writing is read until the timeout', () async {
    final result = await Process.run(
      sh(
        r'(while :; do echo tick || exit; sleep 0.2; done) & echo pid $!; '
        'exit 0',
      ),
      timeout: const Duration(seconds: 2),
    );
    expect(result.exitCode, 0, reason: 'the command itself ended in time');
    expect('tick'.allMatches(result.output).length, greaterThan(2));
    final pid = int.parse(
      RegExp(r'pid (\d+)').firstMatch(result.output)!.group(1)!,
    );
    // Its output is closed, so its next write ends it.
    for (var i = 0; i < 50 && running(pid); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(running(pid), isFalse);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('a command that ended in time is no timeout', () async {
    // The timeout passes within the second of silence.
    final result = await Process.run(
      sh(r'sleep 5 & echo done; exit 0'),
      timeout: const Duration(milliseconds: 800),
    );
    expect(result.exitCode, 0);
    expect(result.output, 'done\n');
  });

  test('nothing of a timed-out command is left open', () async {
    final dir = io.Directory.systemTemp.createTempSync('daravel_process');
    addTearDown(() => deleteTempDirectory(dir));
    final names = io.File('${dir.path}/pipes');
    // Only the pipes of these commands, as each names its own: other test
    // files open and close some in this process meanwhile.
    List<String> open(Set<String> made) => [
      for (final entry in io.Directory(
        '/proc/self/fd',
      ).listSync(followLinks: false).whereType<io.Link>())
        if (_target(entry) case final target? when made.contains(target))
          target,
    ];
    final errors = await unhandled(() async {
      for (var i = 0; i < 3; i++) {
        await expectLater(
          Process.run(
            sh(
              r'p=$(readlink /proc/$$/fd/0 /proc/$$/fd/1 /proc/$$/fd/2); '
              r'echo "$p" >> '
              "'${names.path}'; printf '\\377'; exec sleep 30",
            ),
            input: 'x' * 1000000,
            // Time enough to name them on a busy machine.
            timeout: const Duration(seconds: 2),
          ),
          throwsA(isA<ProcessTimedOutException>()),
        );
      }
    });
    expect(errors, isEmpty);
    final made = names.readAsLinesSync().toSet();
    expect(made, hasLength(3 * 3));
    expect(made, everyElement(startsWith('pipe:')));
    for (var i = 0; i < 50 && open(made).isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(open(made), isEmpty);
  }, testOn: 'linux');

  test('a pool answers the error of a command that times out', () async {
    final errors = await unhandled(() async {
      await expectLater(
        Process.pool(
          [
            ['sleep', '30'],
            ['true'],
            ['sleep', '30'],
          ],
          timeout: const Duration(milliseconds: 500),
          concurrency: 3,
        ),
        throwsA(isA<ProcessTimedOutException>()),
      );
    });
    expect(errors, isEmpty);
  });
}

/// What [link] of `/proc/self/fd` stands for, or null when it was closed
/// before this look at it.
String? _target(io.Link link) {
  try {
    return link.targetSync();
  } on io.FileSystemException {
    return null;
  }
}
