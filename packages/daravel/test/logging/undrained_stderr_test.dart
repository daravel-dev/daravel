@TestOn('!windows')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

void main() {
  test('that stdout is full is told without waiting for a stderr that nobody '
      'drains', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_undrained_');
    addTearDown(() => deleteTempDirectory(dir));
    final program = await compileProgram(
      p.join('test', 'logging', 'undrained_stderr_main.dart'),
      dir,
    );
    final end = File(p.join(dir.path, 'end'));
    // The reader goes after a while, and with it who stands still till then.
    final ended = Process.run('sh', [
      '-c',
      r'''trap '' XFSZ; ulimit -f 16; "$@" 2>&1 >>"$0" | sleep 12''',
      p.join(dir.path, 'out.log'),
      Platform.resolvedExecutable,
      program,
      end.path,
    ]);
    addTearDown(() => ended);
    final waited = Stopwatch()..start();
    while (!end.existsSync() && waited.elapsed < const Duration(seconds: 8)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(end.existsSync(), isTrue, reason: 'The process stands still.');
  });
}
