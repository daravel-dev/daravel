import 'dart:convert';
import 'dart:io';

/// Read the JSON of GET / from stdin, with main checked out in full.
Future<void> main() async {
  try {
    final revision = liveRevision(await stdin.transform(utf8.decoder).join());
    final ancestor = Process.runSync('git', [
      'merge-base',
      '--is-ancestor',
      revision,
      'HEAD',
    ]);
    if (ancestor.exitCode != 0) {
      throw StateError(
        'Live revision $revision is not a known ancestor of main.',
      );
    }
    // Date a merged change when it reached main, even for an old topic branch.
    final log = Process.runSync('git', [
      'log',
      '--first-parent',
      '--format=%H %ct',
      '$revision..HEAD',
      '--',
      'docs/guide',
    ]);
    if (log.exitCode != 0) throw StateError('git log failed: ${log.stderr}');
    final missing = overdueChange(log.stdout as String, DateTime.now());
    if (missing != null) {
      throw StateError(
        'Live revision $revision lacks guide change $missing on main (over one hour old).',
      );
    }
    stdout.writeln('No overdue guide changes since $revision.');
  } catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  }
}

String liveRevision(String json) {
  if (jsonDecode(json) case {'revision': final String sha}) {
    if (RegExp(r'^[0-9a-f]{40}$').hasMatch(sha)) return sha;
  }
  throw const FormatException('Expected a full commit SHA in GET / revision.');
}

/// Inspect every missing guide change. A recent one cannot hide an older one.
String? overdueChange(String log, DateTime now) {
  final cutoff = now.subtract(const Duration(hours: 1));
  for (final line in const LineSplitter().convert(log)) {
    final [sha, seconds] = line.split(' ');
    final date = DateTime.fromMillisecondsSinceEpoch(int.parse(seconds) * 1000);
    if (date.isBefore(cutoff)) return sha;
  }
  return null;
}
