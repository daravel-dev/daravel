import 'dart:convert';
import 'dart:io';

import 'tracked_files.dart';

/// Checks that no file that holds secrets or local data, and none the
/// maintainers keep local, is in the repository ([untracked]):
///
/// ```bash
/// dart tool/tracked_files_check.dart                    # CI: every tracked file
/// dart tool/tracked_files_check.dart --commits <revs>   # the files commits add
/// ```
///
/// Without an argument it reads every tracked file of the repository the
/// current directory is in. With `--commits`, what follows goes to
/// `git log` as it is (`HEAD --not origin/main`), and the files those
/// commits add, copy or rename to are read, also the ones a later commit
/// removes and the ones a merge commit adds beside each parent:
/// `tool/hooks/pre-push` runs it so on the commits about to be pushed.
///
/// It ends with 0 when no file is refused, with 1 when one is, and with 2
/// when it could not look (git failed, or an argument it does not know).
/// The check goes by the path alone; what a file holds is for GitHub's
/// secret scanning. What it writes is UTF-8, as the names git gives it
/// are, whatever the code page of the system.
void main(List<String> args) {
  stdout.encoding = utf8;
  stderr.encoding = utf8;
  final List<String> git;
  final String subject;
  if (args.isEmpty) {
    git = ['ls-files', '-z', '--full-name', ':/'];
    subject = 'tracked file(s)';
  } else if (args.first == '--commits' && args.length > 1) {
    git = [
      '-c',
      'log.showRoot=true',
      'log',
      '-z',
      '-m',
      '--format=',
      '--name-only',
      '--diff-filter=ACR',
      ...args.skip(1),
    ];
    subject = 'file(s) these commits add';
  } else {
    stderr.writeln(
      'Usage: dart tool/tracked_files_check.dart '
      '[--commits <arguments of git log>]',
    );
    exitCode = 2;
    return;
  }
  final ProcessResult listed;
  try {
    listed = Process.runSync(
      'git',
      git,
      stdoutEncoding: null,
      stderrEncoding: utf8,
    );
  } on ProcessException catch (error) {
    stderr.writeln('git did not start, so no file was checked: $error');
    exitCode = 2;
    return;
  }
  if (listed.exitCode != 0) {
    stderr.writeln(
      'git ${git.join(' ')} failed, so no file was checked:\n'
      '${'${listed.stderr}'.trim()}',
    );
    exitCode = 2;
    return;
  }
  // A name that is no UTF-8 is still a name: its other bytes are read.
  final paths = utf8
      .decode(listed.stdout as List<int>, allowMalformed: true)
      .split('\x00')
      .where((path) => path.isNotEmpty)
      .toSet();
  final problems = untrackedProblems(paths);
  if (problems.isEmpty) {
    stdout.writeln(
      'None of ${paths.length} $subject holds secrets or local data by its '
      'path.',
    );
    return;
  }
  stderr.writeln('Not to be in this repository:');
  for (final problem in problems) {
    stderr.writeln('- $problem');
  }
  stderr.writeln(
    'Take the file out of the commit that adds it (the last one: '
    'git rm --cached <file>, then git commit --amend; '
    'git log --diff-filter=A -- <file> names an earlier one). A secret '
    'that was pushed is to be revoked: its commit stays readable.',
  );
  exitCode = 1;
}
