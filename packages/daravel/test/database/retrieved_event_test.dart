import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _seen = [];

final class _Watcher extends ModelObserver<_Observed> {
  @override
  Future<bool?> retrieved(_Observed model) async {
    _seen.add('start ${model.key}');
    await Future<void>.delayed(Duration.zero);
    _seen.add('end ${model.key}');
    return null;
  }
}

final class _Observed extends Model {
  static final definition = ModelDefinition<_Observed>(
    table: 'things',
    factory: _Observed.new,
    observers: [_Watcher()],
  );
  @override
  ModelDefinition<_Observed> get modelDefinition => definition;
}

final class _Overriding extends Model {
  static final definition = ModelDefinition<_Overriding>(
    table: 'things',
    factory: _Overriding.new,
  );
  @override
  ModelDefinition<_Overriding> get modelDefinition => definition;

  @override
  Future<bool> fireEvent(ModelEvent event) async {
    _seen.add('before ${event.name} $key');
    final result = await super.fireEvent(event);
    _seen.add('after $key $result');
    return result;
  }
}

/// The `retrieved` event of the models a query reads.
void main() {
  late DatabaseManager db;

  setUp(() async {
    _seen.clear();
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(db.closeAll);
    await db.statement('create table things (id integer primary key)');
    await db.statement('insert into things values (1), (2)');
  });

  test('an observer is awaited, one model after the other', () async {
    await _Observed.definition.query(db: db).orderBy('id').get();
    expect(_seen, ['start 1', 'end 1', 'start 2', 'end 2']);
  });

  test('an overridden fireEvent is called without an observer', () async {
    await _Overriding.definition.query(db: db).orderBy('id').get();
    expect(_seen, [
      'before retrieved 1',
      'after 1 true',
      'before retrieved 2',
      'after 2 true',
    ]);
  });

  test('events switched off fire nothing', () async {
    final observed = _Observed.definition.hydrate(const {'id': 4});
    await observed.withoutEvents(
      () => observed.fireEvent(ModelEvent.retrieved),
    );
    expect(_seen, isEmpty);
    await observed.fireEvent(ModelEvent.retrieved);
    expect(_seen, ['start 4', 'end 4']);
  });

  // A zone with a microtask queue of its own, as package:fake_async makes:
  // what a model waits for must come through that queue.
  test('events nobody observes complete on the queue of the zone', () {
    final queue = <void Function()>[];
    final done = <String>[];
    Zone.current
        .fork(
          specification: ZoneSpecification(
            scheduleMicrotask: (_, _, _, task) => queue.add(task),
          ),
        )
        .run(() {
          for (final event in ModelEvent.values) {
            final model = _Overriding.definition.hydrate(const {'id': 1});
            unawaited(model.fireEvent(event).then((_) => done.add(event.name)));
          }
          unawaited(
            _Overriding.definition
                .query(db: db)
                .orderBy('id')
                .get()
                .then((models) => done.add('${models.length} models')),
          );
        });
    while (queue.isNotEmpty) {
      queue.removeAt(0)();
    }
    expect(
      done,
      unorderedEquals([for (final e in ModelEvent.values) e.name, '2 models']),
    );
  });
}
