@TestOn('linux')
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../daravel/test/support/compiled_program.dart';
import '../../daravel/test/support/temp_directory.dart';

void main() {
  test('on one processor, two isolates: one can replace the other', () async {
    final status = File('/proc/self/status').readAsStringSync();
    final first = RegExp(r'Cpus_allowed_list:\s*([0-9]+)')
        .firstMatch(status)![1]!;
    try {
      final probe = await Process.run('taskset', ['-c', first, 'true']);
      if (probe.exitCode != 0) {
        return markTestSkipped('taskset: ${probe.stderr}');
      }
    } on ProcessException catch (error) {
      return markTestSkipped('$error');
    }
    final directory = Directory.systemTemp.createTempSync('daravel_one_cpu_');
    addTearDown(() => deleteTempDirectory(directory));
    // Compiled on every processor there is, as in the test of the same name
    // in `daravel`: only the program itself has to be on one.
    final program = await compileProgram(
      'test/support/report_processors.dart',
      directory,
    );
    final result = await Process.run('taskset', [
      '-c',
      first,
      Platform.resolvedExecutable,
      program,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, '2');
  }, timeout: const Timeout(Duration(minutes: 4)));
}
