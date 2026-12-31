@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `unique()` and `index()` of a column that a migration changes, on MySQL
/// and MariaDB. Needs `DARAVEL_TEST_MYSQL`, e.g.
/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'indexes of a changed column (DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  const table = 'change_index_users';
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {'main': ConnectionConfig.fromUrl(url)},
      ),
      drivers: const {
        'mysql': MySqlDriver.fromConfig,
        'mariadb': MySqlDriver.fromConfig,
      },
    );
    schema = SchemaBuilder(await db.executor());
    await schema.dropIfExists(table);
    await schema.create(table, (t) {
      t.id();
      t.string('email', length: 100).nullable();
      t.string('name', length: 100).nullable();
    });
  });

  tearDown(() async {
    await schema.dropIfExists(table);
    await db.closeAll();
  });

  Future<List<String>> indexes() async => [
    for (final row in await db.select(
      'SELECT DISTINCT index_name AS name FROM information_schema.statistics '
      'WHERE table_schema = DATABASE() AND table_name = ? '
      "AND index_name <> 'PRIMARY' ORDER BY 1",
      [table],
    ))
      '${row['name']}',
  ];

  test('are made once, and unique() is enforced', () async {
    for (final length in [100, 120]) {
      await schema.table(table, (t) {
        t.string('email', length: length).unique().change();
        t.string('name', length: length).nullable().index().change();
      });
      expect(await indexes(), ['${table}_email_unique', '${table}_name_index']);
    }
    await db.table(table).insert({'email': 'a@example.com'});
    await expectLater(
      db.table(table).insert({'email': 'a@example.com'}),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
  });

  test('are not made beside one of another name, but beside one that covers '
      'more or only a part', () async {
    await db.statement('CREATE INDEX part ON $table (name(10))');
    await schema.table(table, (t) {
      t.unique(['email'], name: 'own');
      t.index(['name', 'email'], name: 'both');
    });
    await schema.table(table, (t) {
      t.string('email', length: 100).unique().change();
      t.string('name', length: 100).index().change();
    });
    expect(await indexes(), ['both', '${table}_name_index', 'own', 'part']);
  });
}
