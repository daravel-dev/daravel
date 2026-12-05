import 'dart:convert';
import 'dart:io';

import 'tracked_files.dart';

/// Checks that no file that holds secrets or local data, and none the
/// maintainers keep local, is tracked ([untracked]):
///
/// ```bash
/// dart run tool/tracked_files_check.dart          # CI: every tracked file
/// dart run tool/tracked_files_check.dart --stdin  # the paths on stdin
/// ```
///
/// `--stdin` is for `tool/hooks/pre-push`, which gives it the files of the
/// commits about to be pushed. The check goes by the path alone; what a
/// file holds is for GitHub's secret scanning, which refuses a push with a
/// secret it knows.
Future<void> main(List<String> args) async {
  final List<String> paths;
  if (args.contains('--stdin')) {
    paths = await stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .where((line) => line.isNotEmpty)
        .toList();
  } else {
    final listed = Process.runSync('git', [
      '-c',
      'core.quotePath=false',
      'ls-files',
      '-z',
    ], stdoutEncoding: utf8);
    if (listed.exitCode != 0) {
      stderr.writeln('git ls-files failed: ${listed.stderr}');
      exitCode = 2;
      return;
    }
    paths = '${listed.stdout}'
        .split('\x00')
        .where((path) => path.isNotEmpty)
        .toList();
  }
  final problems = untrackedProblems(paths);
  if (problems.isEmpty) {
    stdout.writeln(
      'None of ${paths.length} file(s) holds secrets or local data by its '
      'path.',
    );
    return;
  }
  stderr.writeln('Not to be tracked in this repository:');
  for (final problem in problems) {
    stderr.writeln('- $problem');
  }
  stderr.writeln(
    'Take the file out of the commit (git rm --cached <file>); a secret '
    'that was pushed is to be revoked, since the commit stays readable.',
  );
  exitCode = 1;
}
