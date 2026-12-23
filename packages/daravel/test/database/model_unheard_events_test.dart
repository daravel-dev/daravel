import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// A model that nobody observes skips its events (1.33). What it does and
// holds is what it does and holds with an observer.

final List<String> _heard = [];

/// Hears everything.
final class _Ear extends ModelObserver<Model> {
  const _Ear();

  bool? _note(String event, Model model) {
    _heard.add('$event ${model.isDirty()} ${model.exists}');
    return null;
  }

  @override
  bool? saving(Model model) => _note('saving', model);

  @override
  bool? creating(Model model) => _note('creating', model);
  @override
  bool? created(Model model) => _note('created', model);
  @override
  bool? updating(Model model) => _note('updating', model);
  @override
  bool? updated(Model model) => _note('updated', model);
  @override
  bool? saved(Model model) => _note('saved', model);
  @override
  bool? deleting(Model model) => _note('deleting', model);
  @override
  bool? deleted(Model model) => _note('deleted', model);
}

final class Quiet extends Model {
  static final definition = ModelDefinition<Quiet>(
    table: 'notes',
    factory: Quiet.new,
    guarded: [],
  );
  @override
  ModelDefinition<Quiet> get modelDefinition => definition;
}

final class Loud extends Model {
  /// Changed by a test: the list belongs to the application.
  static final List<ModelObserver<Loud>> ears = [];
  static final definition = ModelDefinition<Loud>(
    table: 'notes',
    factory: Loud.new,
    guarded: [],
    observers: ears,
  );
  @override
  ModelDefinition<Loud> get modelDefinition => definition;
}

final class _LoudEar extends ModelObserver<Loud> {
  const _LoudEar();
  static const _Ear _ear = _Ear();
  @override
  bool? saving(Loud model) => _ear.saving(model);
  @override
  bool? creating(Loud model) => _ear.creating(model);
  @override
  bool? created(Loud model) => _ear.created(model);
  @override
  bool? updating(Loud model) => _ear.updating(model);
  @override
  bool? updated(Loud model) => _ear.updated(model);
  @override
  bool? saved(Loud model) => _ear.saved(model);
  @override
  bool? deleting(Loud model) => _ear.deleting(model);
  @override
  bool? deleted(Loud model) => _ear.deleted(model);
}

void main() {
  late DatabaseManager db;
  final queries = <String>[];

  setUp(() async {
    _heard.clear();
    Loud.ears
      ..clear()
      ..add(const _LoudEar());
    Clock.fake(DateTime.utc(2026, 12, 23, 10));
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await db.statement(
      'CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT, hits INTEGER, '
      'created_at TEXT, updated_at TEXT)',
    );
    queries.clear();
    db.listen((event) => queries.add('${event.sql} ${event.bindings}'));
  });
  tearDown(() async {
    Clock.restore();
    await db.closeAll();
  });

  Future<List<Object?>> life(Model Function() make) async {
    final trace = <Object?>[];
    final model = make();
    void note() => trace.add([
      {...model.attributes},
      {...model.original},
      {...model.getChanges()},
      model.isDirty(),
      model.exists,
      model.wasRecentlyCreated,
    ]);
    model.fill({'text': 'a', 'hits': 1});
    trace.add(await model.save());
    note();
    trace.add(await model.save());
    note();
    model.fill({'text': 'b'});
    trace.add(await model.save());
    note();
    await model.increment('hits', 2);
    note();
    trace.add(await model.delete());
    note();
    trace.add(await model.delete());
    model.fill({'id': 9});
    trace.add(await model.save());
    note();
    return trace;
  }

  test('the same rows, state and SQL with an observer and without', () async {
    final loud = await life(() => Loud.definition.query(db: db).make());
    final loudQueries = [...queries];
    expect(_heard, isNotEmpty);
    await db.statement('DELETE FROM notes');
    _heard.clear();
    queries.clear();
    expect(await life(() => Quiet.definition.query(db: db).make()), loud);
    expect(queries, loudQueries);
    expect(_heard, isEmpty);
  });

  test('the events, their order and what they see', () async {
    final model = Loud.definition.query(db: db).make({'text': 'a'});
    await model.save();
    model.fill({'text': 'b'});
    await model.save();
    await model.delete();
    expect(_heard, [
      'saving true false',
      'creating true false',
      'created true true',
      'saved true true',
      'saving true true',
      'updating true true',
      'updated true true',
      'saved true true',
      'deleting false true',
      'deleted false false',
    ]);
  });

  test('an observer added or taken away counts from the next save', () async {
    Loud.ears.clear();
    final model = await Loud.definition.query(db: db).create({'text': 'a'});
    expect(_heard, isEmpty);
    Loud.ears.add(const _LoudEar());
    await model.update({'text': 'b'});
    expect(_heard, hasLength(4));
    Loud.ears.clear();
    await model.update({'text': 'c'});
    expect(_heard, hasLength(4));
  });

  test('withoutEvents fires none', () async {
    final model = Loud.definition.query(db: db).make({'text': 'a'});
    await model.withoutEvents(model.save);
    expect(_heard, isEmpty);
    expect(model.exists, isTrue);
  });

  test('a value set while a save runs is not lost', () async {
    for (final model in <Model>[
      Loud.definition.query(db: db).make({'text': 'a'}),
      Quiet.definition.query(db: db).make({'text': 'a'}),
    ]) {
      for (final text in ['b', 'c']) {
        final saving = model.save();
        await null;
        model.fill({'text': text});
        await saving;
        await model.save();
        final row = await db.table('notes').where('id', model.key).first();
        expect(row!['text'], text, reason: '${model.runtimeType}');
        expect(model.isDirty(), isFalse);
      }
      // In the same turn it is part of that save.
      final saving = model.save();
      model.fill({'text': 'd'});
      await saving;
      expect(model.isDirty(), isFalse);
      final row = await db.table('notes').where('id', model.key).first();
      expect(row!['text'], 'd', reason: '${model.runtimeType}');
    }
  });
}
