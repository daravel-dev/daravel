import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `refreshDatabase` in a test file of its own, since what fails is its
/// `setUpAll`.
void main() {
  for (final (how, error) in [
    ('migration', 'no table'),
    ('boot', 'no binding'),
  ]) {
    test(
      'refreshDatabase closes its application, once, when the $how fails',
      () async {
        final run = await runDartScript(
          'test/fixtures/refresh_database_fails_main.dart',
          arguments: [how],
        );
        final output = '${run.stdout}';
        expect(output, contains(error), reason: '${run.stderr}');
        expect('application closed'.allMatches(output), hasLength(1));
        expect(run.exitCode, isNot(0));
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}
