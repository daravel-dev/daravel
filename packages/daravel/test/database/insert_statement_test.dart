import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A model that is created is written without a query object where the
/// connection is open. The statement is that of `insertGetId()` of a query,
/// on every dialect, on the model's connection, in the transaction around it.
final class _Recorder implements DatabaseDriver {
  _Recorder(this.dialect, this.asked);

  @override
  final SqlDialect dialect;

  final List<(String, List<Object?>)> asked;

  @override
  String get name => 'recorder';
  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    asked.add((sql, bindings));
    return [
      {'id': 41},
    ];
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    asked.add((sql, bindings));
    return 41;
  }

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    asked.add(('BEGIN', const []));
    return body(_Recorder(dialect, asked));
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Note extends Model {
  static String of = 'notes';
  static String keyName = 'id';
  static String? on;
  @override
  ModelDefinition<_Note> get modelDefinition => ModelDefinition<_Note>(
    table: of,
    factory: _Note.new,
    primaryKey: keyName,
    connection: on,
    timestamps: false,
    guarded: const [],
  );
}

void main() {
  tearDown(() {
    _Note.of = 'notes';
    _Note.keyName = 'id';
    _Note.on = null;
  });

  for (final dialect in SqlDialect.values) {
    final driver = dialect == .postgres ? 'pgsql' : dialect.name;
    final config = ConnectionConfig(driver: driver, database: 'none');

    test('the insert of a new model, on ${dialect.name}', () async {
      final asked = {
        'main': <(String, List<Object?>)>[],
        'other': <(String, List<Object?>)>[],
      };
      final db = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'main',
          connections: {'main': config, 'other': config},
        ),
        drivers: {driver: (name, _) => _Recorder(dialect, asked[name]!)},
      );
      addTearDown(db.closeAll);

      for (final (table, key, connection) in [
        ('notes', 'id', null),
        ('notes', 'number', null),
        ('app.notes', 'id', null),
        ('notes', 'notes.id', null),
        ('notes', 'id', 'other'),
      ]) {
        _Note.of = table;
        _Note.keyName = key;
        _Note.on = connection;
        final list = asked[connection ?? 'main']!;
        // Before the connection is open, and once it is.
        for (var i = 0; i < 2; i++) {
          final note = _Note()
            ..attachDatabase(db)
            ..setAttr('text', 'a')
            ..setAttr('size', 7);
          await note.save();
          expect(note.key, 41);
          await db.table(table, connection: connection).insertGetId({
            'text': 'a',
            'size': 7,
          }, idColumn: key);
          final [written, expected] = list;
          expect(written.$1, expected.$1);
          expect(written.$2, ['a', 7]);
          list.clear();
        }
        await db.transaction(() async {
          await (_Note()
                ..attachDatabase(db)
                ..setAttr('text', 'a'))
              .save();
        }, connection: connection);
        expect(list, hasLength(2));
        expect(list.first.$1, 'BEGIN');
        list.clear();
      }
      expect(asked.values.expand((list) => list), isEmpty);
    });

    test('a table with a name that is none is refused in the future of '
        'save(), on ${dialect.name}', () async {
      final db = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'main',
          connections: {'main': config},
        ),
        drivers: {driver: (_, _) => _Recorder(dialect, [])},
      );
      addTearDown(db.closeAll);
      await db.connection();
      _Note.of = 'no"tes';
      final note = _Note()
        ..attachDatabase(db)
        ..setAttr('text', 'a');
      final saving = note.save();
      await expectLater(saving, throwsA(isA<ArgumentError>()));
      expect(note.exists, isFalse);
      // It can be saved once it can be.
      _Note.of = 'notes';
      expect(await note.save(), isTrue);
    });
  }

  test('a new model without defaults has an original of its own', () {
    final note = _Note()..setAttr('text', 'a');
    expect(note.original, isEmpty);
    expect(note.isDirty('text'), isTrue);
    note.syncOriginal();
    expect(note.original, {'text': 'a'});
    expect(_Note().original, isEmpty);
  });
}
