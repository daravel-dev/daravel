@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `charset()` and `collation()` of a migration, as MySQL and MariaDB keep
/// them (#967). Needs `DARAVEL_TEST_MYSQL`, e.g.
/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'charset() and collation() (DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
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
    await schema.dropIfExists('sc_names');
  });

  tearDown(() async {
    await schema.dropIfExists('sc_names');
    await db.closeAll();
  });

  /// The type, character set and collation of each column.
  Future<Map<String, String>> columns() async => {
    for (final row in await db.select(
      'SELECT column_name AS name, column_type AS type, '
      'character_set_name AS cs, collation_name AS co '
      'FROM information_schema.columns WHERE table_schema = DATABASE() '
      "AND table_name = 'sc_names' ORDER BY ordinal_position",
    ))
      '${row['name']}': '${row['type']} ${row['cs']} ${row['co']}',
  };

  test('a column has its own, and the others the ones of the table', () async {
    await schema.create('sc_names', (t) {
      t.string('plain', length: 20);
      t.string('both', length: 20).charset('latin1').collation('latin1_bin');
      t.string('one', length: 20).nullable().collation('utf8mb4_bin');
      t.string('bytes', length: 20).charset('binary');
    });
    expect(await columns(), {
      'plain': 'varchar(20) utf8mb4 utf8mb4_unicode_ci',
      'both': 'varchar(20) latin1 latin1_bin',
      'one': 'varchar(20) utf8mb4 utf8mb4_bin',
      'bytes': 'varbinary(20) null null',
    });

    await schema.table('sc_names', (t) {
      t.string('plain', length: 20).collation('utf8mb4_bin').change();
      t.string('both', length: 20).change();
    });
    final changed = await columns();
    expect(changed['plain'], 'varchar(20) utf8mb4 utf8mb4_bin');
    expect(
      changed['both'],
      'varchar(20) utf8mb4 utf8mb4_unicode_ci',
      reason: 'not named again, so the ones of the table',
    );
  });

  for (final (charset, collation, expected) in [
    ('latin1', 'latin1_bin', 'latin1 latin1_bin'),
    ('latin1', null, 'latin1 latin1_swedish_ci'),
    (null, 'utf8mb4_bin', 'utf8mb4 utf8mb4_bin'),
    (null, 'latin1_bin', 'latin1 latin1_bin'),
  ]) {
    test('a table of charset $charset and collation $collation', () async {
      await schema.create('sc_names', (t) {
        if (charset != null) {
          t.charset(charset);
        }
        if (collation != null) {
          t.collation(collation);
        }
        t.string('plain', length: 20);
      });
      expect(await columns(), {'plain': 'varchar(20) $expected'});
    });
  }
}
