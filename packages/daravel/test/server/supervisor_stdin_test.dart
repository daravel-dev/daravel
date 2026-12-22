@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// With a terminal on stdin SIGHUP is its hangup and stops the server;
/// without one it swaps to the new release. systemd and a container give a
/// service `/dev/null`, a character device as a terminal is, which Dart's
/// `stdin.hasTerminal` takes for one.
void main() {
  final script = p.join('test', 'server', 'fixtures', 'stdin_terminal.dart');

  Future<String> answer(String shell) async {
    final result = await Process.run('sh', [
      '-c',
      shell,
      Platform.resolvedExecutable,
      script,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return '${result.stdout}'.trim();
  }

  const timeout = Timeout(Duration(minutes: 4));

  test('/dev/null is no terminal: SIGHUP swaps under systemd', () async {
    expect(await answer(r'exec "$0" "$1" < /dev/null'), 'false');
  }, timeout: timeout);

  test('a pipe is none either', () async {
    expect(await answer(r': | "$0" "$1"'), 'false');
  }, timeout: timeout);

  test(
    'a terminal is one',
    () async {
      expect(
        await answer(r'script -qec "$0 $1" /dev/null < /dev/null'),
        'true',
      );
    },
    timeout: timeout,
    testOn: 'linux',
  );
}
