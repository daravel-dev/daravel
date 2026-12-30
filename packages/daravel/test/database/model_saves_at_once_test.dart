import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// save() called again on one new model before the first call is done: a
// handler that forgot an await, or two parts of an application that hold
// the same instance. PHP cannot do that; here one row is made of it.

final class _Person extends Model {
  static final List<ModelObserver<_Person>> ears = [];
  static final ModelDefinition<_Person> definition = ModelDefinition<_Person>(
    table: 'people',
    factory: _Person.new,
    guarded: [],
    observers: ears,
  );

  @override
  ModelDefinition<_Person> get modelDefinition => _Person.definition;
}

final class _Ear extends ModelObserver<_Person> {
  _Ear(this.act);

  final FutureOr<void> Function(ModelEvent event, _Person model) act;

  @override
  Future<bool?> handle(ModelEvent event, _Person model) async {
    await act(event, model);
    return null;
  }
}

void main() {
  late DatabaseManager db;
  final inserts = <String>[];
  Future<List<Object?>> names() async =>
      await db.table('people').orderBy('id').pluck('name') as List<Object?>;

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
      'CREATE TABLE people (id INTEGER PRIMARY KEY, '
      "name TEXT CHECK (name <> 'refused'), created_at TEXT, updated_at TEXT)",
    );
    inserts.clear();
    db.listen((event) {
      if (event.sql.toUpperCase().startsWith('INSERT')) {
        inserts.add(event.sql);
      }
    });
  });
  tearDown(() async {
    _Person.ears.clear();
    await db.closeAll();
  });

  for (final heard in [false, true]) {
    final kind = heard ? 'with an observer' : 'that nobody hears of';
    for (var turns = 0; turns < 6; turns++) {
      test('$kind, $turns turns later: one row', () async {
        if (heard) {
          _Person.ears.add(_Ear((_, _) => Future<void>.value()));
        }
        final model = _Person.definition.query(db: db).make({'name': 'Ana'});
        final first = model.save();
        for (var i = 0; i < turns; i++) {
          await null;
        }
        expect(await Future.wait([first, model.save()]), [true, true]);
        expect(await names(), ['Ana']);
        expect(model.key, 1);
        expect(model.isDirty(), isFalse);
      });
    }
  }

  test('what was set in between is in the row', () async {
    final model = _Person.definition.query(db: db).make({'name': 'Ana'});
    late Future<bool> second;
    var asked = false;
    db.listen((event) {
      if (!asked) {
        asked = true;
        model.setAttr('name', 'Budi');
        second = model.save();
      }
    });
    await model.save();
    await second;
    expect(await names(), ['Budi']);
    expect(inserts, hasLength(1));
  });

  test('an insert that is refused: both are told, and a third can '
      'make the row', () async {
    final model = _Person.definition.query(db: db).make({'name': 'refused'});
    final first = model.save();
    final second = model.save();
    await Future.wait([
      expectLater(first, throwsA(isA<QueryException>())),
      expectLater(second, throwsA(isA<QueryException>())),
    ]);
    expect(model.exists, isFalse);
    model.setAttr('name', 'Ana');
    await model.save();
    expect(await names(), ['Ana']);
  });

  for (final own in [true, false]) {
    test(
      'in ${own ? 'one transaction: one row' : 'a transaction the first is '
                'no part of: neither waits for ever'}',
      () async {
        final model = _Person.definition.query(db: db).make({'name': 'Ana'});
        if (own) {
          await db.transaction(() => Future.wait([model.save(), model.save()]));
        } else {
          // The one connection is the transaction's when the insert is sent.
          final body = Completer<void>();
          final done = db.transaction(() async {
            await body.future;
            await model.save();
          });
          await pumpEventQueue();
          final outside = model.save();
          await pumpEventQueue();
          body.complete();
          await Future.wait([done, outside])
              .timeout(const Duration(seconds: 5));
        }
        expect(await names(), own ? ['Ana'] : contains('Ana'));
      },
    );
  }

  test('in one transaction, from a zone inside it: one row', () async {
    final model = _Person.definition.query(db: db).make({'name': 'Ana'});
    await db.transaction(() async {
      final first = model.save();
      await null;
      await Future.wait([first, runZoned(model.save)]);
    });
    expect(await names(), ['Ana']);
  });

  test('in one transaction, a savepoint that is open already: neither waits '
      'for ever', () async {
    final model = _Person.definition.query(db: db).make({'name': 'Ana'});
    await db
        .transaction(() async {
          final open = Completer<void>();
          final go = Completer<void>();
          final inside = db.transaction(() async {
            open.complete();
            await go.future;
            await model.save();
          });
          await open.future;
          final outside = model.save();
          await pumpEventQueue();
          go.complete();
          await Future.wait([inside, outside]);
        })
        .timeout(const Duration(seconds: 5));
    expect(await names(), contains('Ana'));
  });

  for (var turns = 0; turns < 24; turns += 4) {
    test('a stored one with a new key, saved again $turns turns later: the row '
        'has both', () async {
      final model = await _Person.definition.query(db: db).create({
        'name': 'Ana',
      });
      // As over a network: a statement is on its way for some turns.
      addTearDown(
        db.obstruct(
          (_, {required holdsConnection}) => pumpEventQueue(times: 3),
        ),
      );
      model.setAttr('id', 7);
      final first = model.save();
      for (var turn = 0; turn < turns; turn++) {
        await null;
      }
      model.setAttr('name', 'Eva');
      expect(await Future.wait([first, model.save()]), [true, true]);
      final row = (await db.table('people').get()).single;
      expect((row['id'], row['name']), (7, 'Eva'));
      expect(model.keyForSaveQuery, 7);
      expect(model.isDirty(), isFalse);
    });
  }

  test('a refused insert sent in another error zone: both are told', () async {
    final model = _Person.definition.query(db: db).make({'name': 'refused'});
    final told = <Object>[];
    runZonedGuarded(() => unawaited(model.save()), (error, _) {
      told.add(error);
    });
    await expectLater(
      model.save().timeout(const Duration(seconds: 5)),
      throwsA(isA<QueryException>()),
    );
    expect(told.single, isA<QueryException>());
  });

  test(
    'an insert that is done and whose listener fails: no second row',
    () async {
      var isFirst = true;
      db.listen((event) {
        if (isFirst && event.sql.toUpperCase().startsWith('INSERT')) {
          isFirst = false;
          throw StateError('no place to log to');
        }
      });
      final model = _Person.definition.query(db: db).make({'name': 'Ana'});
      final first = model.save();
      final second = model.save();
      await [
        expectLater(first, throwsStateError),
        expectLater(second, throwsStateError),
      ].wait;
      expect(await names(), ['Ana']);
    },
  );

  test('a creating observer that saves the model itself: one row', () async {
    _Person.ears.add(
      _Ear((event, model) async {
        if (event == ModelEvent.creating && !model.exists) {
          await model.saveQuietly();
          model.setAttr('name', 'Budi');
        }
      }),
    );
    await _Person.definition.query(db: db).create({'name': 'Ana'});
    expect(await names(), ['Budi']);
  });
}
