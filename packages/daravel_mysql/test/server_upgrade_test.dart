import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A pool that outlives an upgrade of its server opens its next connections
/// for the version that answers then.
void main() {
  test('a connection to a server that was upgraded meanwhile has the sql_mode '
      'of the new version', () async {
    final server = await FakeMySql.start();
    addTearDown(server.close);
    server
      ..version = '5.7.44'
      ..other = (_, text) => switch (text) {
        _ when text.contains('VERSION()') => MySqlReply.texts({
          'v': server.version,
        }),
        _
            when text.contains('NO_AUTO_CREATE_USER') &&
                server.version == '8.0.46' =>
          MySqlReply.error(
            1231,
            "Variable 'sql_mode' can't be set to the value of "
            "'NO_AUTO_CREATE_USER'",
          ),
        _ => null,
      };
    final db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      strict: true,
      maxConnections: 1,
      onWarning: (_) {},
    );
    addTearDown(db.close);
    await db.connect();
    expect(server.texts, contains(contains('NO_AUTO_CREATE_USER')));
    server
      ..version = '8.0.46'
      ..texts.clear()
      ..drop();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await db.execute('DO 1');
    expect(server.texts.where((text) => text.contains('sql_mode')), [
      isNot(contains('NO_AUTO_CREATE_USER')),
    ]);

    // The version is asked once, not at each connection.
    server
      ..texts.clear()
      ..drop();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await db.execute('DO 1');
    expect(server.texts.where((text) => text.contains('VERSION()')), isEmpty);
  });
}
