import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `daravel` 1.30 passes `proceed`, and ends a session only while its id
/// still names it. The ids of this version cannot tell.
void main() {
  test('terminateSession with proceed ends nothing and says so', () async {
    final warnings = <String>[];
    // Never connected: a statement sent to the server would throw.
    final driver = MySqlDriver(
      host: '127.0.0.1',
      port: 1,
      database: 'none',
      username: 'none',
      onWarning: warnings.add,
    );
    addTearDown(driver.close);

    expect(await driver.terminateSession('7', proceed: () => true), isFalse);
    expect(warnings.single, contains('Session 7'));
    await expectLater(driver.terminateSession('7'), throwsA(anything));
  });
}
