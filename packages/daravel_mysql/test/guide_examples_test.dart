@Tags(['integration'])
library;

// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/database.md by `dart run tool/docs/generate.dart`: they
// compile and run here, so the guide never shows code that does not work.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

Future<void> placeOrder(Map<String, Object?> row) async {
  // #region mysql-error-code
  try {
    await DB.table('orders').insert(row);
  } on QueryException catch (e) {
    if (e.previous case MySQLServerException(errorCode: 1452)) {
      throw ValidationException.withMessages({
        'customer_id': 'The selected customer id is invalid.',
      });
    }
    rethrow;
  }
  // #endregion mysql-error-code
}

/// Runs only when `DARAVEL_TEST_MYSQL` is set, e.g.
/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'guide examples (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');

  test('a server error is the MySQLServerException package:daravel_mysql '
      'exports, with the server\'s number (#758)', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'mysql',
          'DB_HOST': uri.host,
          'DB_PORT': '${uri.hasPort ? uri.port : 3306}',
          'DB_DATABASE': uri.path.replaceFirst('/', ''),
          'DB_USERNAME': user.first,
          'DB_PASSWORD': user.length > 1 ? Uri.decodeComponent(user[1]) : '',
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      Future<void> drop() async {
        await DB.statement('DROP TABLE IF EXISTS orders');
        await DB.statement('DROP TABLE IF EXISTS customers');
      }

      await drop();
      addTearDown(() => app.run(drop));
      await DB.statement('CREATE TABLE customers (id INT PRIMARY KEY)');
      await DB.statement(
        'CREATE TABLE orders (id INT AUTO_INCREMENT PRIMARY KEY, '
        'customer_id INT NOT NULL, '
        'FOREIGN KEY (customer_id) REFERENCES customers (id))',
      );

      await expectLater(
        placeOrder({'customer_id': 42}),
        throwsA(
          isA<ValidationException>().having(
            (e) => '${e.errors}',
            'errors',
            contains('The selected customer id is invalid.'),
          ),
        ),
      );
      await DB.table('customers').insert({'id': 42});
      await placeOrder({'customer_id': 42});
      expect(await DB.table('orders').count(), 1);
    });
  });
}
