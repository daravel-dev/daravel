import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A primary key that a migration gives to a table that is there. On SQLite,
/// on PostgreSQL when `DARAVEL_TEST_PG` is set, and by the statements for
/// the servers.
void main() {
  forEachDatabase((open) {
    late DatabaseManager db;
    late SchemaBuilder schema;

    setUp(() async {
      db = open();
      schema = await freshSchema(db, ['alter_key_pivot']);
      await schema.create('alter_key_pivot', (t) {
        t.integer('role_id');
        t.integer('user_id');
        t.string('note').nullable();
      });
      await db.table('alter_key_pivot').insert([
        {'role_id': 1, 'user_id': 1, 'note': 'a'},
        {'role_id': 1, 'user_id': 2, 'note': 'b'},
      ]);
    });
    tearDown(() async {
      await schema.dropIfExists('alter_key_pivot');
      await db.closeAll();
    });

    Future<Set<String>> key() async => {
      for (final column in await schema.getColumns('alter_key_pivot'))
        if (column.primary) column.name,
    };

    test('of several columns is there and enforced', () async {
      await schema.table(
        'alter_key_pivot',
        (t) => t.primary(['role_id', 'user_id']),
      );
      expect(await key(), {'role_id', 'user_id'});
      expect(await db.table('alter_key_pivot').orderBy('user_id').get(), [
        {'role_id': 1, 'user_id': 1, 'note': 'a'},
        {'role_id': 1, 'user_id': 2, 'note': 'b'},
      ]);
      await expectLater(
        db.table('alter_key_pivot').insert({'role_id': 1, 'user_id': 2}),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });

    test('over rows that are not unique is refused', () async {
      await expectLater(
        schema.table('alter_key_pivot', (t) => t.primary(['role_id'])),
        throwsA(isA<QueryException>()),
      );
      expect(await db.table('alter_key_pivot').count(), 2);
      expect(await key(), isEmpty);
    });

    test('primary() of a changed column is there, also said twice', () async {
      for (var i = 0; i < 2; i++) {
        await schema.table(
          'alter_key_pivot',
          (t) => t.integer('user_id').primary().change(),
        );
        expect(await key(), {'user_id'});
      }
      expect(await db.table('alter_key_pivot').count(), 2);
    });

    test('over a row without a value is refused, and the row stays', () async {
      await schema.dropIfExists('alter_key_pivot');
      await schema.create('alter_key_pivot', (t) {
        t.integer('role_id').nullable();
        t.string('note').nullable();
      });
      await db.table('alter_key_pivot').insert({'note': 'old'});
      for (final make in <void Function(Blueprint t)>[
        (t) => t.primary(['role_id']),
        (t) => t.integer('role_id').primary().change(),
        (t) => t.primary(['role_id', 'note']),
      ]) {
        await expectLater(
          schema.table('alter_key_pivot', make),
          throwsA(
            db.dialectOf() == SqlDialect.sqlite
                ? isA<StateError>().having(
                    (e) => e.message,
                    'message',
                    contains('[role_id]'),
                  )
                : isA<QueryException>(),
          ),
        );
      }
      expect(await db.table('alter_key_pivot').get(), [
        {'role_id': null, 'note': 'old'},
      ]);
      expect(await key(), isEmpty);
    });

    test(
      'of a new column that the rows have no value for is refused',
      () async {
        for (final make in <void Function(Blueprint t)>[
          (t) => t
            ..integer('code').nullable()
            ..primary(['code']),
          (t) => t
            ..integer('code')
            ..primary(['code']),
          (t) => t.integer('code').primary(),
          (t) => t.string('code').primary(),
          (t) => t
            ..string('code').nullable()
            ..primary(['code', 'user_id']),
          (t) => t
            ..dropColumn('note')
            ..integer('note').primary(),
        ]) {
          // In a transaction, as a migration runs there: outside of one the
          // statements before the refused one stay, in PostgreSQL.
          await expectLater(
            db.transaction(
              () async =>
                  SchemaBuilder(await db.executor())
                      .table('alter_key_pivot', make),
            ),
            throwsA(
              db.dialectOf() == SqlDialect.sqlite
                  ? isA<StateError>().having(
                      (e) => e.message,
                      'message',
                      allOf(contains('primary key'), contains('table.id(')),
                    )
                  : isA<QueryException>(),
            ),
          );
          expect(await key(), isEmpty);
        }
        expect(await db.table('alter_key_pivot').orderBy('user_id').get(), [
          {'role_id': 1, 'user_id': 1, 'note': 'a'},
          {'role_id': 1, 'user_id': 2, 'note': 'b'},
        ]);
      },
    );

    test('of a new column is made where it has a value, or no row', () async {
      await schema.table('alter_key_pivot', (t) {
        t.string('kind').defaultTo('x');
        t.primary(['kind', 'user_id']);
      });
      expect(await key(), {'kind', 'user_id'});
      expect(await db.table('alter_key_pivot').pluck('kind'), ['x', 'x']);

      await schema.dropIfExists('alter_key_pivot');
      await schema.create('alter_key_pivot', (t) => t.string('note'));
      await schema.table('alter_key_pivot', (t) => t.integer('code').primary());
      expect(await key(), {'code'});
    });

    test('of id() numbers the rows', () async {
      await schema.table('alter_key_pivot', (t) => t.id());
      expect(await key(), {'id'});
      expect(await db.table('alter_key_pivot').orderBy('id').pluck('id'), [
        1,
        2,
      ]);
    });

    test('of a table that has one is refused', () async {
      await schema.table('alter_key_pivot', (t) => t.primary(['user_id']));
      await expectLater(
        schema.table(
          'alter_key_pivot',
          (t) => t.primary(['role_id', 'user_id']),
        ),
        throwsA(isA<QueryException>()),
      );
      expect(await key(), {'user_id'});
    });
  });

  test('primary() of a changed column on PostgreSQL ends the change', () async {
    final server = _Postgres();
    await SchemaBuilder(server).table('orders', (t) {
      t.string('code').primary().change();
      t.string('note').change();
    });
    expect(server.statements.where((s) => s.contains('PRIMARY KEY')), [
      'ALTER TABLE "orders" ADD PRIMARY KEY ("code")',
    ]);
    expect(server.statements.last, contains('PRIMARY KEY'));
  });

  test('the statements of PostgreSQL, MySQL and MariaDB', () {
    final blueprint = Blueprint('role_user', alter: true)
      ..integer('role_id')
      ..primary(['role_id', 'user_id']);
    expect(const PostgresSchemaGrammar().compileAlter(blueprint), [
      'ALTER TABLE "role_user" ADD COLUMN "role_id" INTEGER NOT NULL',
      'ALTER TABLE "role_user" ADD CONSTRAINT '
          '"role_user_role_id_user_id_primary" '
          'PRIMARY KEY ("role_id", "user_id")',
    ]);
    for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
      expect(MySqlSchemaGrammar(dialect).compileAlter(blueprint), [
        'ALTER TABLE `role_user` ADD COLUMN `role_id` INT NOT NULL',
        'ALTER TABLE `role_user` ADD PRIMARY KEY (`role_id`, `user_id`)',
      ]);
    }
  });
}

/// Knows of no key, and keeps the statements it gets.
final class _Postgres implements QueryExecutor {
  final statements = <String>[];

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => const [];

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
