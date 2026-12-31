import 'dart:async';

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

final class Soft extends Model {
  static late ModelDefinition<Soft> definition;
  @override
  ModelDefinition<Soft> get modelDefinition => definition;
}

final class _Nothing extends ModelObserver<Soft> {
  const _Nothing();
}

/// Does [act] at [event].
final class _Power extends ModelObserver<Loud> {
  const _Power(this.event, this.act);

  final String event;
  final FutureOr<bool?> Function() act;

  FutureOr<bool?> _at(String name) => name == event ? act() : null;

  @override
  FutureOr<bool?> saving(Loud model) => _at('saving');
  @override
  FutureOr<bool?> creating(Loud model) => _at('creating');
  @override
  FutureOr<bool?> created(Loud model) => _at('created');
  @override
  FutureOr<bool?> updating(Loud model) => _at('updating');
  @override
  FutureOr<bool?> deleting(Loud model) => _at('deleting');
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

  // Skipped events are for models nobody observes. With a skip that goes too
  // far these fail.
  group('An observer keeps its power:', () {
    test('one that throws stops the write', () async {
      for (final event in ['saving', 'creating', 'updating', 'deleting']) {
        Loud.ears.clear();
        final model = Loud.definition.query(db: db).make({'text': 'a'});
        if (event == 'updating' || event == 'deleting') {
          await model.save();
        }
        model.fill({'text': 'b'});
        Loud.ears.add(_Power(event, () => throw StateError(event)));
        final rows = await db.table('notes').get();
        await expectLater(
          event == 'deleting' ? model.delete() : model.save(),
          throwsA(isA<StateError>().having((e) => e.message, 'message', event)),
        );
        expect(await db.table('notes').get(), rows, reason: event);
        expect(model.isDirty('text'), isTrue, reason: event);
        expect(model.exists, event == 'updating' || event == 'deleting');
      }
    });

    test('one that cancels does too', () async {
      for (final event in ['saving', 'creating', 'updating', 'deleting']) {
        Loud.ears.clear();
        final model = Loud.definition.query(db: db).make({'text': 'a'});
        if (event == 'updating' || event == 'deleting') {
          await model.save();
        }
        model.fill({'text': 'b'});
        Loud.ears.add(_Power(event, () => false));
        final rows = await db.table('notes').get();
        expect(
          await (event == 'deleting' ? model.delete() : model.save()),
          isFalse,
          reason: event,
        );
        expect(await db.table('notes').get(), rows, reason: event);
        expect(model.isDirty('text'), isTrue, reason: event);
      }
    });

    test('and one that calls withoutEvents silences only that', () async {
      late Loud other;
      Loud.ears.add(
        _Power('creating', () async {
          await other.withoutEvents(other.save);
          return null;
        }),
      );
      other = Loud.definition.query(db: db).make({'text': 'other'});
      final model = Loud.definition.query(db: db).make({'text': 'a'});
      await model.save();
      await pumpEventQueue();
      expect(_heard, [
        'saving true false',
        'creating true false',
        'created true true',
        'saved true true',
      ]);
      expect(other.exists, isTrue);
      expect(await db.table('notes').count(), 2);
    });
  });

  test('withoutEvents fires none', () async {
    final model = Loud.definition.query(db: db).make({'text': 'a'});
    await model.withoutEvents(model.save);
    expect(_heard, isEmpty);
    expect(model.exists, isTrue);
  });

  test('two withoutEvents at once: quiet until both are done, and heard '
      'again after that', () async {
    final model = Loud.definition.query(db: db).make({'text': 'a'});
    final first = Completer<void>();
    final second = Completer<void>();
    final a = model.withoutEvents(() => first.future);
    final b = model.withoutEvents(() => second.future);
    first.complete();
    await a;
    await model.save();
    expect(_heard, isEmpty, reason: 'the second still runs');
    second.complete();
    await b;
    model.fill({'text': 'b'});
    await model.save();
    expect(_heard, hasLength(4), reason: 'none runs any more');

    // One inside the other, and one that throws.
    _heard.clear();
    await expectLater(
      model.withoutEvents(() async {
        await model.withoutEvents(() async {});
        await model.fireEvent(ModelEvent.saved);
        throw StateError('inside');
      }),
      throwsStateError,
    );
    expect(_heard, isEmpty);
    await model.fireEvent(ModelEvent.saved);
    expect(_heard, hasLength(1));
  });

  group('What is set before the write is sent is part of it', () {
    // Turns that both kinds of model take before their statement is made.
    final writes = <String, (int, Future<void> Function(Model model))>{
      'save() of a new one': (2, (model) => model.save()),
      'save() of a changed one': (
        2,
        (model) => (model..fill({'hits': 5})).save(),
      ),
      'increment()': (1, (model) => model.increment('hits')),
    };
    for (final MapEntry(key: name, value: (turns, write)) in writes.entries) {
      test(name, () async {
        for (final make in <Model Function()>[
          () => Loud.definition.query(db: db).make({'text': 'a', 'hits': 1}),
          () => Quiet.definition.query(db: db).make({'text': 'a', 'hits': 1}),
        ]) {
          for (var turn = 0; turn < turns; turn++) {
            final model = make();
            if (name != 'save() of a new one') {
              await model.save();
            }
            final set = name == 'increment()' ? 'updated_at' : 'text';
            final writing = write(model);
            for (var i = 0; i < turn; i++) {
              await null;
            }
            model.setAttr(set, '2020-01-01 00:00:00');
            await writing;
            final row = await db.table('notes').where('id', model.key).first();
            final reason = '${model.runtimeType} in turn $turn';
            expect(row![set], '2020-01-01 00:00:00', reason: reason);
            expect(model.isDirty(), isFalse, reason: reason);
          }
        }
      });
    }

    test('a soft delete(), and restore()', () async {
      await db.statement('ALTER TABLE notes ADD COLUMN deleted_at TEXT');
      ModelDefinition<Soft> kind(List<ModelObserver<Soft>> observers) =>
          ModelDefinition<Soft>(
            table: 'notes',
            factory: Soft.new,
            guarded: [],
            softDeletes: true,
            observers: observers,
          );
      for (final observers in <List<ModelObserver<Soft>>>[
        [const _Nothing()],
        [],
      ]) {
        final reason = '${observers.length} observers';
        Soft.definition = kind(observers);
        final model = await Soft.definition.query(db: db).create({'text': 'a'});
        final deleting = model.delete();
        expect(model.trashed, isFalse, reason: reason);
        // The stamp of the delete replaces it.
        model.setAttr('updated_at', '2020-01-01 00:00:00');
        await deleting;
        expect(model.trashed, isTrue, reason: reason);
        expect(model.isDirty(), isFalse, reason: reason);
        Future<Map<String, Object?>?> row() =>
            db.table('notes').where('id', model.key).first();
        expect((await row())!['updated_at'], startsWith('2026'));
        final restoring = model.restore();
        expect(model.trashed, isTrue, reason: reason);
        model.setAttr('deleted_at', '2020-01-01 00:00:00');
        await restoring;
        expect(model.trashed, isFalse, reason: reason);
        expect((await row())!['deleted_at'], isNull, reason: reason);
      }
    });
  });

  test('after an insert whose listener threw, the next save writes all of the '
      'row again, the key that the database made too', () async {
    final model = Loud.definition.query(db: db).make({'text': 'a'});
    Loud.ears
      ..clear()
      ..add(
        _Power('created', () {
          model.syncOriginal();
          throw StateError('refused');
        }),
      );
    await expectLater(model.save(), throwsStateError);
    Loud.ears.clear();
    await model.save();
    expect(model.getChanges().keys, unorderedEquals(model.attributes.keys));
    expect(model.getChanges()['id'], model.key);
    await model.save();
    expect(model.isDirty(), isFalse);
  });

  test('what is set at any moment of an update is saved by it or is still to '
      'be saved', () async {
    var later = 0;
    for (var turns = 0; turns < 12; turns++) {
      for (final made in <Model>[
        Loud.definition.query(db: db).make({'text': 'a'}),
        Quiet.definition.query(db: db).make({'text': 'a'}),
      ]) {
        await made.save();
        made.setAttr('text', 'b');
        final saving = made.save();
        for (var turn = 0; turn < turns; turn++) {
          await null;
        }
        made.setAttr('text', 'c');
        await saving;
        final reason = '${made.runtimeType} after $turns turns';
        Future<Object?> text() async =>
            (await db.table('notes').where('id', made.key).first())!['text'];
        final saved = await text();
        expect(made.original['text'], saved, reason: reason);
        expect(made.isDirty('text'), saved != 'c', reason: reason);
        if (saved == 'b') {
          later++;
        }
        await made.save();
        expect(await text(), 'c', reason: reason);
      }
    }
    expect(later, greaterThan(2), reason: 'set while the statement ran');
  });

  test('a value that equals the one of the row but is not the same is no '
      'part of the original after a save', () async {
    for (final definition in <ModelDefinition<Model>>[
      Loud.definition,
      Quiet.definition,
    ]) {
      final made = await definition.query(db: db).create({'text': 'a'});
      final read = (await definition.query(db: db).find(made.key!))!;
      final reason = '${read.runtimeType}';
      read
        ..setAttr('id', '${made.key}')
        ..setAttr('text', 'b');
      await read.save();
      expect(read.getChanges().keys, isNot(contains('id')), reason: reason);
      expect(read.original['id'], made.key, reason: reason);
      expect(read.attributes['id'], '${made.key}', reason: reason);
      expect(read.original['text'], 'b', reason: reason);
    }
  });

  test('a value set while the write runs waits for the next save', () async {
    for (final model in <Model>[
      Loud.definition.query(db: db).make({'text': 'a'}),
      Quiet.definition.query(db: db).make({'text': 'a'}),
    ]) {
      db.listen((_) {
        if (model.attributes['text'] == 'a') {
          model.fill({'text': 'b'});
        }
      });
      await model.save();
      expect(model.isDirty('text'), isTrue, reason: '${model.runtimeType}');
      await model.save();
      final row = await db.table('notes').where('id', model.key).first();
      expect(row!['text'], 'b');
    }
  });
}
