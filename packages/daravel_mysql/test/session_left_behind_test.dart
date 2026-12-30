// What a transaction changes for its session goes with its connection, however
// it is written; and a listener that fails is no error of the query.
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

void main() {
  late FakeMySql server;
  late MySqlDriver db;

  Future<void> open({void Function(String)? onWarning}) async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    server.other = (_, text) =>
        text.contains('VERSION()') ? MySqlReply.texts({'v': '8.4.0'}) : null;
    db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 1,
      onWarning: onWarning ?? (_) {},
    );
    await db.connect();
    addTearDown(() => db.close());
  }

  for (final (sql, isLentAgain) in const [
    (r'USE index$archive', false),
    ('USE indexes', false),
    ('/*!50000USE index_old */', false),
    ('SELECT n FROM t USE INDEX (a)', true),
    ('SELECT n FROM t USE KEY(a)', true),
    ("SET /*!50000time_zone = '+08:00' */", false),
    ("SET /*!50000 time_zone = '+08:00' */", false),
    ("SET /*M!100000time_zone = '+08:00' */", false),
    ('SET /*!50000foreign_key_checks = 0 */', false),
    ("SET /*!50000sql_mode = '' */", false),
    ('SELECT 1 AS my_time_zone', true),
  ]) {
    test('$sql in a transaction: its connection is '
        '${isLentAgain ? 'lent again' : 'closed'}', () async {
      await open();
      await db.execute('DO 1');
      final before = server.connections;
      await db.transaction((tx) => UnpreparedExecutor.run(tx, sql));
      await db.execute('DO 2');
      expect(server.connections, isLentAgain ? before : before + 1);
    });
  }

  test('a query is done when its listener fails and so does the warning of '
      'that', () async {
    await open(onWarning: (_) => throw StateError('no place to log to'));
    db.queryWaited = (_) => throw StateError('broken');
    await db.execute('INSERT INTO t VALUES (1)');
    expect(
      server.texts.where((text) => text.startsWith('INSERT')),
      hasLength(1),
    );
  });
}
