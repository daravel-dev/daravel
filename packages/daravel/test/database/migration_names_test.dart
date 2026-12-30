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

  test('one that is listed twice runs once', () async {
    final migrator = Migrator(db, const [_Users(), _Users()]);
    expect(await migrator.run(), ['create']);
    expect(await migrator.rollback(), ['create']);
  });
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
