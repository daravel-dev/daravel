import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A coordinator that is saturated from a lag of 0 refuses every broadcast
/// between the isolates of a server, idle or not.
void main() {
  Iterable<ConfigIssue> issues(String value) {
    final env = Env.fromMap({
      'APP_ENV': 'testing',
      'COORDINATOR_LAG_SHED_MS': value,
    });
    return ConfigValidator()
        .validate(env, ConfigRepository()..register(AppConfig.fromEnv(env)))
        .where((issue) => issue.isError);
  }

  for (final bad in ['0', '-1', '0.5', '50ms']) {
    test('COORDINATOR_LAG_SHED_MS=$bad stops the start', () {
      expect(
        issues(bad).single.message,
        allOf(contains('COORDINATOR_LAG_SHED_MS'), contains('got $bad')),
      );
    });
  }

  test('1 or more, or none, is good', () {
    expect([...issues('1'), ...issues('')], isEmpty);
  });
}
