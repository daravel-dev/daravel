import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'test_runs.dart';

/// Runs the tests of a package again and again and lists which failed, how
/// often and in which rounds: the way to find, and to prove gone, a test
/// that fails now and then.
///
/// ```bash
/// dart run tool/release/repeat.dart packages/daravel test/server/serve_swap_test.dart
/// dart run tool/release/repeat.dart --times=20 --load=16 packages/daravel \
///   test/http/server_engine_test.dart --name='keep-alive'
/// ```
///
/// What follows the package goes to `dart test` as it is. Options, before
/// the package:
///
/// - `--times=10`: the rounds.
/// - `--limit=<minutes>`: stops then, and reports the rounds that ended.
/// - `--jobs=<n>`: the suites at once (`dart test --concurrency`); half of
///   the processors this process may use (`taskset` counts) by default, or
///   what the package's `dart_test.yaml` sets.
/// - `--shard=2/4`: only that part of the package's test files.
/// - `--load=<n>`: `n` busy processes beside the tests, on the same
///   processors: a test that only fails on a busy machine fails here.
/// - `--json`: one JSON document on stdout, the progress on stderr.
///
/// It ends with 0 when every round passed, 1 when a test failed, 2 when a
/// round gave no result (the time limit, nothing ran, a program that did
/// not start) or the load ended early, and 64 for a wrong command line.
Future<void> main(List<String> args) async {
  final signals = stopOnSignals();
  try {
    exitCode = await repeatCommand(args);
  } finally {
    for (final subscription in signals) {
      await subscription.cancel();
    }
  }
}

/// `repeat.dart` with [args]; the exit code. [test] replaces `dart test`
/// (the self-test).
Future<int> repeatCommand(
  List<String> args, {
  StringSink? out,
  StringSink? err,
  List<String>? test,
}) async {
  final output = out ?? stdout;
  final errors = err ?? stderr;
  var times = 10;
  Duration? limit;
  int? jobs;
  Shard? shard;
  var load = 0;
  var json = false;
  final rest = [...args];
  try {
    while (rest.isNotEmpty && rest.first.startsWith('--')) {
      final arg = rest.removeAt(0);
      switch (arg.split('=')) {
        case ['--json']:
          json = true;
        case ['--times', final value]:
          times = positive(arg, value);
        case ['--limit', final value]:
          limit = Duration(minutes: positive(arg, value));
        case ['--jobs', final value]:
          jobs = positive(arg, value);
        case ['--load', final value]:
          load = positive(arg, value);
        case ['--shard', final value]:
          shard = Shard.parse(value);
        default:
          throw UsageError('Unknown option: $arg');
      }
    }
    if (rest.isEmpty) {
      throw const UsageError('Which package? For example packages/daravel.');
    }
    if (!File('${rest.first}/pubspec.yaml').existsSync()) {
      throw UsageError('${rest.first} is not a package directory.');
    }
    if (shard != null && rest.skip(1).any((a) => !a.startsWith('-'))) {
      throw const UsageError('--shard chooses the files: name none.');
    }
    if (load > 0 && Platform.isWindows) {
      throw const UsageError('--load needs sh; Windows has none.');
    }
  } on UsageError catch (error) {
    errors.writeln(
      '$error\nUsage: dart run tool/release/repeat.dart [--times=10] '
      '[--limit=<minutes>] [--jobs=<n>] [--shard=<i>/<n>] [--load=<n>] '
      '[--json] <package> [files and options of dart test]',
    );
    return 64;
  }

  final package = rest.removeAt(0);
  if (shard != null) {
    rest.addAll(shard.of(testFiles(package)));
  }
  final progress = json ? errors : output;
  final count = FailureCount();
  final watch = Stopwatch()..start();
  var started = 0;
  Future<void> repeat() async {
    while (started < times) {
      final left = limit == null
          ? const Duration(days: 1)
          : limit - watch.elapsed;
      if (left <= Duration.zero) {
        break;
      }
      started++;
      final round = Stopwatch()..start();
      final report = await runTests(
        package,
        jobs: jobs,
        limit: left,
        arguments: rest,
        test: test,
      );
      count.add(report);
      progress.writeln(
        'round $started of $times: ${report.passed} passed, '
        '${report.failures.length} failed, ${report.skipped} skipped, '
        '${round.elapsed.inSeconds} s'
        '${report.problem == null ? '' : ' (${report.problem})'}',
      );
    }
  }

  final (result: _, :lost) = await withLoad(load, repeat);
  if (lost > 0) {
    errors.writeln('$lost of $load busy processes ended too early.');
  }

  if (json) {
    output.writeln(
      jsonEncode({
        'package': package,
        'asked': times,
        'rounds': count.rounds,
        'clean': count.clean,
        'problem': ?count.problem,
        if (lost > 0) 'load_lost': lost,
        'failures': [
          for (final MapEntry(key: name, value: failure) in count.ranked)
            {
              'test': name,
              'failed': failure.rounds.length,
              'rounds': failure.rounds,
              'error': failure.error,
            },
        ],
      }),
    );
  } else {
    output.writeln(
      '\n${count.clean} of $times rounds passed.'
      '${count.problem == null ? '' : ' Without a result: ${count.problem}.'}',
    );
    for (final line in failureLines(count)) {
      output.writeln(line);
    }
  }
  if (count.failures.isNotEmpty) {
    return 1;
  }
  // With less than the load asked for, a pass has not shown it.
  return count.clean == times && lost == 0 ? 0 : 2;
}

/// Each failing test with how often and when it failed, and the first
/// lines of its first error.
List<String> failureLines(FailureCount count) => [
  for (final MapEntry(key: name, value: failure) in count.ranked) ...[
    'failed ${failure.rounds.length} of ${count.rounds} '
        '(round ${failure.rounds.join(', ')}): $name',
    for (final line
        in const LineSplitter().convert(failure.error.trim()).take(4))
      '    $line',
  ],
];

/// The number [value] of the option [arg], 1 or more.
int positive(String arg, String value) {
  final number = int.tryParse(value);
  return number != null && number > 0
      ? number
      : throw UsageError('Not a whole number above 0: $arg');
}
