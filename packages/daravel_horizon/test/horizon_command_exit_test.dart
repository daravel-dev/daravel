import 'dart:io';

import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// `dartisan horizon` ends its process once the supervisors have stopped.
/// In a process of its own, since only there an open port shows: it keeps
/// the isolate, and with it the process, alive after `main` has returned.
void main() {
  test('the process of the horizon command ends after horizon:terminate, '
      'with the code the command returned', () async {
    final dir = Directory.systemTemp.createTempSync('horizon_exit_');
    addTearDown(() => deleteTempDirectory(dir));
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

  test('a store that no longer answers does not keep the process of the '
      'horizon command alive', () async {
    final dir = Directory.systemTemp.createTempSync('horizon_hangs_');
    addTearDown(() => deleteTempDirectory(dir));
    final run = await runDartScript(
      'test/horizon_command_exit_main.dart',
      environment: {'HORIZON_TEST_DIR': dir.path, 'HORIZON_TEST_HANGS': '1'},
    );
    expect(
      '${run.stdout}',
      contains('horizon returned 0'),
      reason: '${run.stderr}',
    );
    expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('the horizon command stops its workers when its dashboard cannot be '
      'served: the process ends', () async {
    final dir = Directory.systemTemp.createTempSync('horizon_taken_');
    addTearDown(() => deleteTempDirectory(dir));
    final run = await runDartScript(
      'test/horizon_command_exit_main.dart',
      environment: {'HORIZON_TEST_DIR': dir.path, 'HORIZON_TEST_TAKEN': '1'},
    );
    expect(
      '${run.stdout}',
      contains('horizon failed'),
      reason: '${run.stderr}',
    );
    expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final (how, stop) in [
    ('SIGTERM', 'signal'),
    ('horizon:terminate', 'terminate'),
  ]) {
    test(
      'on $how the horizon command stops within HORIZON_SHUTDOWN_TIMEOUT, '
      'and the job it cut short is available again, its attempt counted',
      () async {
        final dir = Directory.systemTemp.createTempSync('horizon_deadline_');
        addTearDown(() => deleteTempDirectory(dir));
        final run = await runDartScript(
          'test/horizon_shutdown_deadline_main.dart',
          environment: {
            'HORIZON_TEST_DIR': dir.path,
            'HORIZON_TEST_STOP': stop,
          },
        );
        final out = '${run.stdout}';
        expect(run.exitCode, 0, reason: '$out${run.stderr}');
        final stopped = RegExp(r'horizon returned 0 after (\d+) ms')
            .firstMatch(out);
        expect(stopped, isNotNull, reason: '$out${run.stderr}');
        // 2 s, plus ending the worker; the default would be 30 s.
        expect(int.parse(stopped!.group(1)!), lessThan(15000), reason: out);
        expect(out, contains('jobs 1: reserved_at=null attempts=1'));
      },
      testOn: stop == 'signal' ? '!windows' : null,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}
