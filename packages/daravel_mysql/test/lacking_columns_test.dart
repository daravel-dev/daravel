// ignore_for_file: invalid_use_of_internal_member (the framework's own)
@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `SchemaBuilder.lacking` on MySQL and MariaDB: the statements that `migrate`
/// prints for a table that an older release of Laravel's package has made. Runs
/// only when `DARAVEL_TEST_MYSQL` is set (see `mysql_integration_test.dart`).
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('lacking columns (DARAVEL_TEST_MYSQL not set)', () {}, skip: true);
    return;
  }

  DatabaseManager connect() {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    return DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(
            driver: 'mysql',
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.hasPort ? uri.port : 3306,
            username: user.first,
            password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
          ),
        },
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
    );
  }

  // A table of its own: other files work on this database too.
  const table = 'lacking_columns';

  void define(Blueprint table, {bool whole = true}) {
    table.id();
    table.string('name');
    if (whole) {
      table.timestamp('expires_at').nullable().index();
      table.string('uuid').unique();
      table.uuid('batch').nullable();
      table.json('flags');
    }
  }

  test('what it prints adds the columns to a table with rows', () async {
    final db = connect();
    addTearDown(db.closeAll);
    final schema = SchemaBuilder(await db.executor());
    addTearDown(() => schema.dropIfExists(table));
    await schema.dropIfExists(table);
    await schema.create(table, (table) => define(table, whole: false));
    await db.table(table).insert({'name': 'old'});

    final told = await schema.lacking(table, define);
    expect(told.single, contains('[expires_at], [uuid], [batch], [flags]'));
    for (final statement in told.single.split('run: ').last.split('; ')) {
      await (await db.executor()).execute(statement);
    }

    expect(await schema.lacking(table, define), isEmpty);
    expect(await db.table(table).whereNull('uuid').count(), 1);
    final row = {'name': 'new', 'uuid': 'u', 'flags': '{}'};
    await db.table(table).insert(row);
    await expectLater(
      db.table(table).insert(row),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
  });
}
