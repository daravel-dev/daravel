import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// A model that names a connection writes there: each statement of a save
// asks for the table by itself, and one on the default connection would
// find another table of the same name.

final class Report extends Model {
  static final definition = ModelDefinition<Report>(
    table: 'reports',
    factory: Report.new,
    connection: 'reporting',
    guarded: [],
  );
  @override
  ModelDefinition<Report> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;

  setUp(() async {
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': const ConnectionConfig(
            driver: 'sqlite',
            database: ':memory:',
          ),
          'reporting': const ConnectionConfig(
            driver: 'sqlite',
            database: ':memory:',
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    for (final connection in ['main', 'reporting']) {
      await db.statement(
        'CREATE TABLE reports (id INTEGER PRIMARY KEY, title TEXT, '
        'n INTEGER DEFAULT 0, created_at TEXT, updated_at TEXT)',
        const [],
        connection,
      );
      await db.table('reports', connection: connection).insert({
        'id': 1,
        'title': 'of $connection',
      });
    }
  });

  Future<List<Object?>> titles(String connection) async => [
    for (final row
        in await db
            .table('reports', connection: connection)
            .orderBy('id')
            .get())
      row['title'],
  ];

  test('its rows are made, changed and deleted on its connection', () async {
    final made = Report()
      ..attachDatabase(db)
      ..fill({'title': 'made'});
    await made.save();
    expect(made.key, 2);
    expect(await titles('reporting'), ['of reporting', 'made']);

    final read = (await Report.definition.query(db: db).find(1))!;
    read['title'] = 'changed';
    await read.save();
    await read.increment('n');
    expect(await titles('reporting'), ['changed', 'made']);
    for (final (connection, n) in [('reporting', 1), ('main', 0)]) {
      expect(
        await db
            .table('reports', connection: connection)
            .where('id', 1)
            .value<Object?>('n'),
        n,
        reason: connection,
      );
    }

    await made.delete();
    expect(await titles('reporting'), ['changed']);
    expect(await titles('main'), ['of main']);
    expect(
      await db
          .table('reports', connection: 'main')
          .value<Object?>('updated_at'),
      isNull,
    );
  });

  test('in a transaction of the default connection too', () async {
    await expectLater(
      db.transaction(() async {
        final read = (await Report.definition.query(db: db).find(1))!;
        read['title'] = 'changed';
        await read.save();
        throw StateError('undone');
      }),
      throwsStateError,
    );
    // The other connection's transaction is not this one's.
    expect(await titles('reporting'), ['changed']);
  });

  test('also the one whose row is the first use of its connection', () async {
    // Only the default one is open, and has the table.
    final fresh = DatabaseManager(db.config);
    addTearDown(fresh.closeAll);
    await fresh.statement(
      'CREATE TABLE reports (id INTEGER PRIMARY KEY, created_at TEXT, '
      'updated_at TEXT)',
    );
    final made = Report()
      ..attachDatabase(fresh)
      ..fill({'id': 7});
    await expectLater(made.save(), throwsA(isA<QueryException>()));
    expect(await fresh.table('reports').count(), 0);
  });
}
