@TestOn('!windows')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

void main() {
  test('once nobody reads stderr any more, what is written there is '
      'gone', () async {
    final dir = Directory.systemTemp.createTempSync('stderr_after_reader_');
    addTearDown(() => deleteTempDirectory(dir));
    final program = await compileProgram(
      p.join('test', 'logging', 'stderr_after_reader_main.dart'),
      dir,
    );
    for (var run = 0; run < 5; run++) {
      final opened = File(p.join(dir.path, 'opened$run'));
      final end = File(p.join(dir.path, 'end$run'));
      await Process.run('sh', [
        '-c',
        r'''"$@" 2>&1 >/dev/null | head -c 1''',
        'sh',
        Platform.resolvedExecutable,
        program,
        opened.path,
        end.path,
      ]);
      expect(end.existsSync(), isTrue);
      expect(opened.readAsStringSync(), 'its own');
    }
  });
}
