import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

void main() {
  test('the MySQL driver refuses a pool that is not a number', () {
    for (final pool in <Object>['abc', 0, false]) {
      expect(
        () => MySqlDriver.fromConfig(
          'reporting',
          ConnectionConfig(
            driver: 'mysql',
            database: 'x',
            options: {'pool': pool},
          ),
        ),
        throwsA(isA<ConfigException>()),
      );
    }
  });
}
