@TestOn('!windows')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

void main() {
  test('a supervisor whose stdout is a file hands on to the one that replaces '
      'it', () async {
    final dir = Directory.systemTemp.createTempSync('supervisor_output_');
    addTearDown(() => deleteTempDirectory(dir));
    final program = await compileProgram(
      p.join('test', 'server', 'supervisor_output_main.dart'),
      dir,
    );
    final real = File(p.join(dir.path, 'real.log'));
    final came = File(p.join(dir.path, 'came'));
    final result = await Process.run('sh', [
      '-c',
      r'''exec "$@" >>"$0" 2>&1''',
      real.path,
      Platform.resolvedExecutable,
      program,
      came.path,
    ]);
    expect(result.exitCode, 0, reason: real.readAsStringSync());
    expect(came.readAsLinesSync(), unorderedEquals(['to stdout', 'to stderr']));
    expect(real.readAsStringSync(), isNot(contains('to std')));
  });
}
