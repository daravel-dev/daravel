@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Schema.getColumns` tells which columns are the primary key on PostgreSQL
/// too. With `DARAVEL_TEST_PG`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  test('the columns of the primary key', () async {
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': const ConnectionConfig(
            driver: 'pgsql',
            database: '',
          ).withUrl(url!),
        },
      ),
    );
    addTearDown(db.closeAll);
    final schema = SchemaBuilder(await db.executor());
    Future<List<String>> keys(String columns) async {
      await db.statement('DROP TABLE IF EXISTS primary_columns');
      await db.statement('CREATE TABLE primary_columns ($columns)');
      return [
        for (final column in await schema.getColumns('primary_columns'))
          if (column.primary) column.name,
      ];
    }

    addTearDown(() => db.statement('DROP TABLE IF EXISTS primary_columns'));
    expect(await keys('v INT UNIQUE, "Id" SERIAL PRIMARY KEY'), ['Id']);
    expect(await keys('a INT, b INT, c INT, PRIMARY KEY (c, a)'), ['a', 'c']);
    expect(await keys('a INT UNIQUE NOT NULL, b INT'), isEmpty);
    expect(await keys('a INT, b TEXT, PRIMARY KEY (a) INCLUDE (b)'), ['a']);
  }, skip: url == null || url.isEmpty ? 'DARAVEL_TEST_PG not set' : false);
}
