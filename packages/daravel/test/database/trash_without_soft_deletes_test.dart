import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// A bulk write that is about soft deleted rows, on a model that has none:
// Laravel knows no `restore()` and no `onlyTrashed()` there
// (SoftDeletingScope::extend adds them), so nothing is written here either.

final class _Record extends Model {
  static final ModelDefinition<_Record> definition = ModelDefinition<_Record>(
    table: 'records',
    factory: _Record.new,
    timestamps: false,
  );

  @override
  ModelDefinition<_Record> get modelDefinition => _Record.definition;
}

void main() {
  late DatabaseManager db;
  final writes = <String>[];
  ModelQuery<_Record> records() => _Record.definition.query(db: db);

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    // A column of that name that is the application's own.
    await db.statement(
      'CREATE TABLE records (id INTEGER PRIMARY KEY, deleted_at TEXT)',
    );
    await db.table('records').insert([
      {'id': 7, 'deleted_at': '2025-01-01 00:00:00'},
      {'id': 8, 'deleted_at': null},
    ]);
    writes.clear();
    db.listen((event) {
      if (!event.sql.toUpperCase().startsWith('SELECT')) {
        writes.add(event.sql);
      }
    });
  });
  tearDown(() => db.closeAll());

  for (final (name, write) in <(String, Future<int> Function())>[
    ('restore()', () => records().restore()),
    ('onlyTrashed().restore()', () => records().onlyTrashed().restore()),
    (
      'onlyTrashed().forceDelete()',
      () => records().onlyTrashed().forceDelete(),
    ),
    ('onlyTrashed().delete()', () => records().onlyTrashed().delete()),
    (
      'onlyTrashed().update()',
      () => records().onlyTrashed().update({'deleted_at': null}),
    ),
  ]) {
    test('$name is refused, and writes nothing', () async {
      await expectLater(write(), throwsStateError);
      expect(writes, isEmpty);
      expect(await db.table('records').orderBy('id').pluck('deleted_at'), [
        '2025-01-01 00:00:00',
        null,
      ]);
    });
  }

  test('withTrashed() and withoutTrashed() change nothing there', () async {
    expect(await records().withTrashed().whereKey(7).forceDelete(), 1);
    expect(await records().withoutTrashed().delete(), 1);
  });
}
