import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `dropUnique()` on PostgreSQL, where Laravel's `unique()` is a constraint
/// of the table, which `DROP INDEX` is refused for, and Daravel's is an
/// index. By the statements here, and on a server when `DARAVEL_TEST_PG` is
/// set.
void main() {
  test('drops a constraint as one, and an index as one', () async {
    final server = _Postgres(constraints: {'users_email_unique'});
    await SchemaBuilder(server).table('users', (t) {
      t.dropForeign(['team_id']);
      t.dropUnique('users_name_unique');
      t.dropUnique('users_email_unique');
      t.dropColumn('email');
    });
    expect(server.statements, [
      'ALTER TABLE "users" DROP CONSTRAINT "users_team_id_foreign"',
      'DROP INDEX "users_name_unique"',
      'ALTER TABLE "users" DROP CONSTRAINT "users_email_unique"',
      'ALTER TABLE "users" DROP COLUMN "email"',
    ]);
  });

  test('finds a name that PostgreSQL has cut to 63 bytes', () async {
    // What `unique()` calls it, in Laravel and here.
    const name =
        'users_national_identity_card_number_country_of_issue_team_id_unique';
    final server = _Postgres(constraints: {name.substring(0, 63)});
    await SchemaBuilder(server).table('users', (t) => t.dropUnique(name));
    expect(server.statements.single, startsWith('ALTER TABLE "users" DROP'));
  });

  test('a change that drops no index asks nothing', () async {
    final server = _Postgres(constraints: const {});
    await SchemaBuilder(server).table('users', (t) => t.dropColumn('email'));
    expect(server.asked, 0);
  });

  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('on PostgreSQL (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  test('drops what Laravel and what Daravel made', () async {
    final db = postgresFromUrl(url);
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['drop_unique_users']);
    addTearDown(() => schema.dropIfExists('drop_unique_users'));
    await schema.create('drop_unique_users', (t) {
      t.string('email');
      t.string('name').unique();
    });
    await db.statement(
      'alter table "drop_unique_users" add constraint '
      '"drop_unique_users_email_unique" unique ("email")',
    );
    final users = {'email': 'a@example.com', 'name': 'Ani'};
    await db.table('drop_unique_users').insert(users);
    final long = 'drop_unique_users_${'long' * 12}_unique';
    await db.statement(
      'alter table "drop_unique_users" add constraint "$long" '
      'unique ("email", "name")',
    );
    await schema.table('drop_unique_users', (t) {
      t.dropUnique('drop_unique_users_email_unique');
      t.dropUnique(long);
      t.dropUnique('drop_unique_users_name_unique');
    });
    await db.table('drop_unique_users').insert(users);
    expect(await db.table('drop_unique_users').count(), 2);
  }, tags: 'integration');
}

/// Knows [constraints], and keeps the statements it gets.
final class _Postgres implements QueryExecutor {
  _Postgres({required this.constraints});

  final Set<String> constraints;
  final statements = <String>[];
  var asked = 0;

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    asked++;
    expect(sql, contains('pg_constraint'));
    expect(bindings, ['"users"']);
    return [
      for (final name in constraints) {'name': name},
    ];
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    statements.add(sql);
    return 0;
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => throw UnimplementedError();
}
