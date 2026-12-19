import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// Model.increment() and decrement() fire `updating` before the write and
// `updated` after it, as Laravel's incrementOrDecrement does on a model that
// exists; `updating` returning false cancels the write (#485). Like Laravel,
// the write goes by the model's key without global scopes, as save() does.

final class CounterObserver extends ModelObserver<Counter> {
  const CounterObserver();
  static final events = <String>[];
  static bool cancel = false;

  @override
  bool? updating(Counter model) {
    events.add('updating:${model.getAttr<int>('hits')}:${model.getDirty()}');
    return cancel ? false : null;
  }

  @override
  bool? updated(Counter model) {
    events.add('updated:${model.getAttr<int>('hits')}:${model.getChanges()}');
    return null;
  }

  @override
  bool? saving(Counter model) {
    events.add('saving');
    return null;
  }

  @override
  bool? saved(Counter model) {
    events.add('saved');
    return null;
  }
}

final class Counter extends Model {
  static final ModelDefinition<Counter> definition = ModelDefinition<Counter>(
    table: 'counters',
    factory: Counter.new,
    guarded: [],
    timestamps: false,
    observers: const [CounterObserver()],
    globalScopes: [(q) => q.where('tenant', 1)],
  );

  @override
  ModelDefinition<Counter> get modelDefinition => Counter.definition;
}

void main() {
  late DatabaseManager db;
  ModelQuery<Counter> counters() => Counter.definition.query(db: db);
  Future<int?> stored(int id) async =>
      (await db.table('counters').where('id', id).first())?['hits'] as int?;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await SchemaBuilder(await db.executor()).create('counters', (t) {
      t.id();
      t.integer('tenant');
      t.integer('hits').defaultTo(0);
      t.string('label').nullable();
    });
    CounterObserver.events.clear();
    CounterObserver.cancel = false;
  });

  tearDown(() => db.closeAll());

  test('increment fires updating then updated, not saving or saved', () async {
    final counter = await counters().create({'tenant': 1, 'hits': 3});
    CounterObserver.events.clear();
    expect(await counter.increment('hits', 2, {'label': 'x'}), 1);
    expect(CounterObserver.events, [
      'updating:5:{hits: 5, label: x}',
      'updated:5:{hits: 5, label: x}',
    ]);
    expect(await stored(counter.getAttr<int>('id')), 5);
    expect(counter.isDirty(), isFalse);
    expect(counter.wasChanged('hits'), isTrue);
  });

  test('decrement fires the same events', () async {
    final counter = await counters().create({'tenant': 1, 'hits': 3});
    CounterObserver.events.clear();
    await counter.decrement('hits');
    expect(CounterObserver.events, [
      'updating:2:{hits: 2}',
      'updated:2:{hits: 2}',
    ]);
    expect(await stored(counter.getAttr<int>('id')), 2);
  });

  test('updating returning false cancels the write', () async {
    final counter = await counters().create({'tenant': 1, 'hits': 3});
    CounterObserver.events.clear();
    CounterObserver.cancel = true;
    expect(await counter.increment('hits'), 0);
    expect(CounterObserver.events, ['updating:4:{hits: 4}']);
    expect(await stored(counter.getAttr<int>('id')), 3);
    // As in Laravel, the model keeps the value it was given, unsaved.
    expect(counter.isDirty('hits'), isTrue);
  });

  test('withoutEvents keeps the old quiet increment', () async {
    final counter = await counters().create({'tenant': 1, 'hits': 3});
    CounterObserver.events.clear();
    await counter.withoutEvents(() => counter.increment('hits'));
    expect(CounterObserver.events, isEmpty);
    expect(await stored(counter.getAttr<int>('id')), 4);
  });

  test('the write goes by key without global scopes, as save() does', () async {
    final counter = await counters().create({'tenant': 1, 'hits': 3});
    // The row leaves the scope behind the model's back.
    await db.table('counters').where('id', counter.getAttr<int>('id')).update({
      'tenant': 2,
    });
    expect(await counter.increment('hits'), 1);
    expect(await stored(counter.getAttr<int>('id')), 4);
  });
}
