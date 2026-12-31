import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The name is all the `migrations` table knows of a migration: two of one
/// name are one there.
void main() {
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = sqliteInMemory();
    schema = SchemaBuilder(await db.executor());
  });
  tearDown(() => db.closeAll());

  const migrations = <Migration>[_Users(), _Orders()];
  final refused = throwsA(
    isA<StateError>().having(
      (e) => e.message,
      'message',
      allOf(contains('[create]'), contains('_Users'), contains('_Orders')),
    ),
  );

  test('two migrations of one name are refused before anything runs', () async {
    await expectLater(Migrator(db, migrations).run(), refused);
    expect(await schema.hasTable('users'), isFalse);
  });

  test('and before anything is dropped', () async {
    await Migrator(db, const [_Users()]).run();
    await schema.create('orders', (t) => t.id());
    for (final undo in [
      () => Migrator(db, migrations).rollback(),
      () => Migrator(db, migrations).reset(),
      () => Migrator(db, migrations).fresh(),
    ]) {
      await expectLater(undo(), refused);
    }
    expect(await schema.getTables(), containsAll(['users', 'orders']));
  });

  test('two of one class are refused as well', () async {
    await Migrator(db, const [_Named('users')]).run();
    final both = Migrator(db, const [_Named('orders'), _Named('users')]);
    await schema.create('orders', (t) => t.id());
    await expectLater(both.rollback(), throwsStateError);
    expect(await schema.getTables(), containsAll(['users', 'orders']));
  });

  for (final lock in ['', 'off']) {
    test('one that is listed twice runs once'
        '${lock.isEmpty ? '' : ', without the lock too'}', () async {
      final db = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(
              driver: 'sqlite',
              database: ':memory:',
              options: {'migration_lock_timeout': lock},
            ),
          },
        ),
      );
      addTearDown(db.closeAll);
      final migrator = Migrator(db, const [_Users(), _Users()]);
      expect(await migrator.run(), ['create']);
      expect(await migrator.rollback(), ['create']);
    });
  }
}

final class _Users extends Migration {
  const _Users();

  @override
  String get name => 'create';

  @override
  Future<void> up(SchemaBuilder schema) =>
      schema.create('users', (t) => t.id());

  @override
  Future<void> down(SchemaBuilder schema) => schema.drop('users');
}

/// Copied from [_Users], and its name forgotten.
final class _Orders extends Migration {
  const _Orders();

  @override
  String get name => 'create';

  @override
  Future<void> up(SchemaBuilder schema) =>
      schema.create('orders', (t) => t.id());

  @override
  Future<void> down(SchemaBuilder schema) => schema.drop('orders');
}

final class _Named extends Migration {
  const _Named(this.table);

  final String table;

  @override
  String get name => 'create';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create(table, (t) => t.id());

  @override
  Future<void> down(SchemaBuilder schema) => schema.drop(table);
}
