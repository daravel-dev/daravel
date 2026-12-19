@TestOn('linux')
library;

import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('a process held to one processor sizes itself for one', () async {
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
    final result = await Process.run('taskset', [
      '-c',
      first,
      Platform.resolvedExecutable,
      'test/support/report_processors.dart',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, '1 1 enough');
  });
}
