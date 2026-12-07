import 'dart:io';

import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `dartisan horizon` ends its process once the supervisors have stopped.
/// In a process of its own, since only there an open port shows: it keeps
/// the isolate, and with it the process, alive after `main` has returned.
void main() {
  test('the process of the horizon command ends after horizon:terminate, '
      'with the code the command returned', () async {
    final dir = Directory.systemTemp.createTempSync('horizon_exit_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final run = await runDartScript(
      'test/horizon_command_exit_main.dart',
      environment: {'HORIZON_TEST_DIR': dir.path},
    );
    expect(
      '${run.stdout}',
      contains('horizon returned 0'),
      reason: '${run.stderr}',
    );
    expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
