import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A model read with a `select` that leaves its key out cannot tell its row:
/// what needs the row refuses, and a key set on the model afterwards never
/// makes it another one's.
final class Slip extends Model {
  static final ModelDefinition<Slip> definition = ModelDefinition<Slip>(
    table: 'slips',
    factory: Slip.new,
    guarded: [],
    softDeletes: true,
  );

  @override
  ModelDefinition<Slip> get modelDefinition => definition;
}

/// Its listener names it anew before each save.
final class HeardSlip extends Model {
  static final ModelDefinition<HeardSlip> definition =
      ModelDefinition<HeardSlip>(
        table: 'slips',
        factory: HeardSlip.new,
        guarded: [],
        observers: const [_Renames()],
      );

  @override
  ModelDefinition<HeardSlip> get modelDefinition => definition;
}

final class _Renames extends ModelObserver<HeardSlip> {
  const _Renames();

  @override
  bool? saving(HeardSlip model) {
    model.setAttr('title', 'by the listener');
    return null;
  }
}

void main() {
  late DatabaseManager db;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await db.statement(
      'CREATE TABLE slips (id INTEGER PRIMARY KEY, title TEXT, hits INTEGER, '
      'created_at TEXT, updated_at TEXT, deleted_at TEXT)',
    );
    await db.table('slips').insert([
      {'id': 7, 'title': 'seven', 'hits': 1},
      {'id': 9, 'title': 'nine', 'hits': 1},
    ]);
  });
  tearDown(() => db.closeAll());

  Future<Slip> partial() => Slip.definition
      .query(db: db)
      .select(['title', 'hits'])
      .where('id', 7)
      .firstOrFail();

  Future<Object?> rows() => db.table('slips').orderBy('id').get();

  final refuses = throwsA(
    isA<MissingAttributeException>()
        .having((e) => e.attribute, 'attribute', 'id')
        .having((e) => e.table, 'table', 'slips')
        .having((e) => '$e', 'message', contains("'id' to the select")),
  );

  final uses = <String, Future<Object?> Function(Slip)>{
    'save': (m) => (m..setAttr('title', 'edited')).save(),
    'delete': (m) => m.delete(),
    'forceDelete': (m) => m.forceDelete(),
    'restore': (m) => m.restore(),
    'refresh': (m) => m.refresh(),
    'fresh': (m) => m.fresh(),
    'touch': (m) => m.touch(),
    'increment': (m) => m.increment('hits'),
    'decrement': (m) => m.decrement('hits'),
  };

  for (final MapEntry(key: name, value: use) in uses.entries) {
    test('$name refuses, also with a key set on the model', () async {
      final before = await rows();
      await expectLater(use(await partial()), refuses);
      final keyed = (await partial())..setAttr('id', 9);
      await expectLater(use(keyed), refuses);
      expect(keyed.exists, isTrue);
      expect(await rows(), before);
    });
  }

  test('save refuses what was to be written when it was called', () async {
    // Put back before the save has had a turn.
    final model = (await partial())..setAttr('title', 'edited');
    final saving = model.save();
    model.setAttr('title', 'seven');
    await expectLater(saving, refuses);
  });

  test('a save that had nothing to write leaves a later edit alone', () async {
    final before = await rows();
    final model = await partial();
    final saving = model.save();
    model.setAttr('title', 'edited');
    expect(await saving, isTrue);
    expect(model.getDirty(), {'title': 'edited'});
    expect(await rows(), before);
    await expectLater(model.save(), refuses);
  });

  test('what a listener sets is of the save that it hears', () async {
    final model = await HeardSlip.definition
        .query(db: db)
        .select(['title'])
        .where('id', 7)
        .firstOrFail();
    await expectLater(model.save(), refuses);
  });

  test('its key for a query is null, not the one set on it', () async {
    final model = await partial();
    expect(model.keyForSaveQuery, isNull);
    model.setAttr('id', 9);
    expect(model.keyForSaveQuery, isNull);
    expect(model.key, 9);
  });

  test('a save with nothing to write does nothing, as before', () async {
    expect(await (await partial()).save(), isTrue);
  });

  test('a key read under another name is no key', () async {
    final model = await Slip.definition
        .query(db: db)
        .select(['id as slip_id', 'title'])
        .where('id', 7)
        .firstOrFail();
    await expectLater(model.delete(), refuses);
  });

  test('with the key in the select it writes, and goes on by it', () async {
    final model = await Slip.definition
        .query(db: db)
        .select(['id', 'title'])
        .where('id', 7)
        .firstOrFail();
    model.setAttr('title', 'edited');
    expect(await model.save(), isTrue);
    expect(await model.forceDelete(), isTrue);
    expect(await db.table('slips').pluck('id'), [9]);
    // Saved again, it is a new row, whose key it knows.
    model.setAttr('title', 'again');
    expect(await model.save(), isTrue);
    model.setAttr('title', 'edited again');
    expect(await model.save(), isTrue);
    expect(await db.table('slips').orderBy('id').pluck('title'), [
      'edited again',
      'nine',
    ]);
  });

  test('a copy of it is a new model', () async {
    final copy = (await partial()).replicate()..setAttr('id', 12);
    expect(await copy.save(), isTrue);
    copy.setAttr('title', 'copy');
    expect(await copy.save(), isTrue);
    expect(
      await db.table('slips').where('id', 12).value<String>('title'),
      'copy',
    );
  });
}
