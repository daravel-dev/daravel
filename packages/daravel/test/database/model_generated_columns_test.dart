import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `ModelDefinition(generated:)` (#904): the columns the database computes.
/// Saves leave them out of the insert and the update, mass assignment
/// ignores them, and a model still reads them.
final class Person extends Model {
  static final ModelDefinition<Person> definition = ModelDefinition<Person>(
    table: 'people',
    factory: Person.new,
    guarded: const [],
    timestamps: false,
    generated: const ['full_name', 'name_length', 'meta'],
  );
  @override
  ModelDefinition<Person> get modelDefinition => definition;
}

/// The same table, with only `full_name` fillable.
final class ListedPerson extends Model {
  static final ModelDefinition<ListedPerson> definition =
      ModelDefinition<ListedPerson>(
        table: 'people',
        factory: ListedPerson.new,
        fillable: const ['first', 'last', 'full_name'],
        timestamps: false,
        generated: const ['full_name', 'name_length', 'meta'],
      );
  @override
  ModelDefinition<ListedPerson> get modelDefinition => definition;
}

/// The same table, totally guarded.
final class GuardedPerson extends Model {
  static final ModelDefinition<GuardedPerson> definition =
      ModelDefinition<GuardedPerson>(
        table: 'people',
        factory: GuardedPerson.new,
        timestamps: false,
        generated: const ['full_name', 'name_length', 'meta'],
      );
  @override
  ModelDefinition<GuardedPerson> get modelDefinition => definition;
}

/// Sets a generated column in every `*ing` hook of a save.
final class _SetsGenerated extends ModelObserver<ObservedPerson> {
  const _SetsGenerated();

  @override
  bool? saving(ObservedPerson model) {
    model.setAttr('full_name', 'from saving');
    return null;
  }

  @override
  bool? creating(ObservedPerson model) {
    model.setAttr('name_length', 99);
    return null;
  }

  @override
  bool? updating(ObservedPerson model) {
    model.setAttr('name_length', 98);
    return null;
  }

  @override
  bool? updated(ObservedPerson model) {
    if (ObservedPerson.throwOnUpdated) {
      ObservedPerson.throwOnUpdated = false;
      throw StateError('updated observer');
    }
    return null;
  }
}

/// The same table, with [_SetsGenerated].
final class ObservedPerson extends Model {
  static bool throwOnUpdated = false;
  static final ModelDefinition<ObservedPerson> definition =
      ModelDefinition<ObservedPerson>(
        table: 'people',
        factory: ObservedPerson.new,
        guarded: const [],
        timestamps: false,
        generated: const ['full_name', 'name_length', 'meta'],
        observers: const [_SetsGenerated()],
      );
  @override
  ModelDefinition<ObservedPerson> get modelDefinition => definition;
}

/// Notes the generated column each `*ed` hook of a save sees, then sets it.
final class _SetsGeneratedLate extends ModelObserver<LatePerson> {
  const _SetsGeneratedLate();

  bool? _see(String event, LatePerson model) {
    LatePerson.saw.add((event, model['full_name']));
    model.setAttr('full_name', 'from $event');
    return null;
  }

  @override
  bool? created(LatePerson model) => _see('created', model);

  @override
  bool? updated(LatePerson model) => _see('updated', model);

  @override
  bool? saved(LatePerson model) => _see('saved', model);
}

/// The same table, with [_SetsGeneratedLate].
final class LatePerson extends Model {
  static final List<(String, Object?)> saw = [];
  static final ModelDefinition<LatePerson> definition =
      ModelDefinition<LatePerson>(
        table: 'people',
        factory: LatePerson.new,
        guarded: const [],
        timestamps: false,
        generated: const ['full_name', 'name_length', 'meta'],
        observers: const [_SetsGeneratedLate()],
      );
  @override
  ModelDefinition<LatePerson> get modelDefinition => definition;
}

void main() {
  late Directory base;
  late Application app;

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_model_generated');
    app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .create();
    await app.boot();
    await app.run(
      () => DB.statement(
        'CREATE TABLE people (id INTEGER PRIMARY KEY, first TEXT NOT NULL, '
        'last TEXT NOT NULL, visits INTEGER NOT NULL DEFAULT 0, '
        "full_name TEXT GENERATED ALWAYS AS (first || ' ' || last) VIRTUAL, "
        'name_length INTEGER GENERATED ALWAYS AS (length(first)) STORED, '
        "meta TEXT GENERATED ALWAYS AS (json_object('first', first)) VIRTUAL)",
      ),
    );
  });

  tearDown(() async {
    Model.preventSilentlyDiscardingAttributes = false;
    ObservedPerson.throwOnUpdated = false;
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  test('create() with the map of another model leaves the generated columns '
      'out, and a read model has them', () {
    return app.run(() async {
      final ada = await Person.definition.query().create({
        'first': 'Ada',
        'last': 'Lovelace',
      });
      final read = (await Person.definition.query().find(ada.key!))!;
      expect(read['full_name'], 'Ada Lovelace');
      expect(read['name_length'], 3);

      final copy = await Person.definition.query().create(
        {...read.toMap()}..remove('id'),
      );
      final row = await DB.table('people').where('id', copy.key).first();
      expect(row!['full_name'], 'Ada Lovelace');
      expect(row['name_length'], 3);
    });
  });

  test('mass assignment ignores them, even where it refuses other keys', () {
    final person = Person()
      ..fill({'first': 'Ada', 'full_name': 'x', 'NAME_LENGTH': 9});
    expect(person.getDirty(), {'first': 'Ada'});

    final listed = ListedPerson()..fill({'first': 'Ada', 'full_name': 'x'});
    expect(listed.getDirty(), {'first': 'Ada'});
    expect(ListedPerson.definition.isFillable('full_name'), isFalse);
    expect(Person.definition.isFillable('Full_Name'), isFalse);
    expect(Person.definition.isFillable('first'), isTrue);

    Model.preventSilentlyDiscardingAttributes = true;
    expect(
      () => Person()..fill({'full_name': 'x'}),
      returnsNormally,
      reason: 'a generated column is ignored, not refused',
    );
    expect(() => GuardedPerson()..fill({'full_name': 'x'}), returnsNormally);
    expect(
      () => GuardedPerson()..fill({'first': 'Ada'}),
      throwsA(isA<MassAssignmentException>()),
    );
  });

  test('save() leaves out a generated column set on the model', () {
    return app.run(() async {
      final person = Person()
        ..setAttr('first', 'Ada')
        ..setAttr('last', 'Lovelace')
        ..setAttr('full_name', 'written');
      await person.save();
      final inserted = await DB.table('people').where('id', person.key).first();
      expect(inserted!['full_name'], 'Ada Lovelace');

      final read = (await Person.definition.query().find(person.key!))!
        ..setAttr('first', 'Grace')
        ..setAttr('name_length', 99);
      await read.save();
      final updated = await DB.table('people').where('id', person.key).first();
      expect(updated!['full_name'], 'Grace Lovelace');
      expect(updated['name_length'], 5);
    });
  });

  test('an update with only generated columns changed writes nothing', () {
    return app.run(() async {
      final person = await Person.definition.query().create({
        'first': 'Ada',
        'last': 'Lovelace',
      });
      final read = (await Person.definition.query().find(person.key!))!
        ..setAttr('full_name', 'written');
      final queries = <String>[];
      DB.listen((event) => queries.add(event.sql));
      expect(await read.save(), isTrue);
      // Not written, so dropped here too: the model keeps what it read.
      expect(read['full_name'], 'Ada Lovelace');
      expect(
        queries.where(
          (sql) => sql.trimLeft().toLowerCase().startsWith('update'),
        ),
        isEmpty,
      );
    });
  });

  test('a generated column set on a new model is never dirty, and the '
      'insert does not keep it', () {
    return app.run(() async {
      final person = Person()
        ..setAttr('first', 'Ada')
        ..setAttr('last', 'Lovelace')
        ..setAttr('full_name', 'written')
        ..setAttr('Name_Length', 99);
      expect(person.isDirty('full_name'), isFalse);
      expect(person.isDirty('Name_Length'), isFalse);
      expect(person.getDirty(), {'first': 'Ada', 'last': 'Lovelace'});

      await person.save();
      // An insert reports no changes, as in Laravel (#851).
      expect(person.getChanges(), isEmpty);
      expect(person.attributes, {
        'id': person.key,
        'first': 'Ada',
        'last': 'Lovelace',
      });
      expect(person.isDirty(), isFalse);
      // Not written, so not held as if the database had it.
      expect(person.hasAttribute('full_name'), isFalse);
      expect(person.hasAttribute('Name_Length'), isFalse);
      expect(person.original.containsKey('full_name'), isFalse);
      expect(person.original.containsKey('Name_Length'), isFalse);

      await person.refresh();
      expect(person['full_name'], 'Ada Lovelace');
      expect(person['name_length'], 3);
      expect(person.isDirty(), isFalse);
    });
  });

  test('an update neither names a generated column as changed nor keeps a '
      'value set for it; refresh() reads the new one', () {
    return app.run(() async {
      final created = await Person.definition.query().create({
        'first': 'Ada',
        'last': 'Lovelace',
      });
      final read = (await Person.definition.query().find(created.key!))!
        ..setAttr('first', 'Grace')
        ..setAttr('name_length', 99)
        ..setAttr('FULL_NAME', 'written');
      expect(read.isDirty('name_length'), isFalse);
      expect(read.isDirty('FULL_NAME'), isFalse);
      expect(read.getDirty(), {'first': 'Grace'});

      await read.save();
      expect(read.getChanges(), {'first': 'Grace'});
      expect(read.wasChanged('name_length'), isFalse);
      expect(read.wasChanged(), isTrue);
      expect(read.isDirty(), isFalse);
      // The values read from the database stay; the ones set are dropped.
      expect(read['name_length'], 3);
      expect(read.original['name_length'], 3);
      expect(read['full_name'], 'Ada Lovelace');
      expect(read.hasAttribute('FULL_NAME'), isFalse);
      expect(read.original.containsKey('FULL_NAME'), isFalse);

      await read.refresh();
      expect(read['name_length'], 5);
      expect(read['full_name'], 'Grace Lovelace');
    });
  });

  test('replicate() leaves the generated columns out', () {
    return app.run(() async {
      final created = await Person.definition.query().create({
        'first': 'Ada',
        'last': 'Lovelace',
      });
      final read = (await Person.definition.query().find(created.key!))!
        ..setAttr('Full_Name', 'written');
      final copy = read.replicate();
      expect(
        copy.attributes.keys,
        unorderedEquals(['first', 'last', 'visits']),
      );
      expect(await copy.save(), isTrue);
      final row = await DB.table('people').where('id', copy.key).first();
      expect(row!['full_name'], 'Ada Lovelace');
    });
  });

  group('a write that names a generated column throws an ArgumentError '
      'before it sets or sends anything:', () {
    late List<String> queries;
    late Person read;

    Matcher refused(String column) => throwsA(
      isA<ArgumentError>().having(
        (e) => '${e.message} ${e.invalidValue}',
        'message',
        allOf(contains(column), contains('generated')),
      ),
    );

    Future<void> prepare() async {
      final created = await Person.definition.query().create({
        'first': 'Ada',
        'last': 'Lovelace',
      });
      read = (await Person.definition.query().find(created.key!))!;
      queries = <String>[];
      DB.listen((event) => queries.add(event.sql));
    }

    test('increment() of the column', () {
      return app.run(() async {
        await prepare();
        final before = Map<String, Object?>.of(read.attributes);
        await expectLater(
          read.increment('name_length'),
          refused('name_length'),
        );
        await expectLater(
          read.decrement('Name_Length'),
          refused('Name_Length'),
        );
        expect(read.attributes, before);
        expect(read.isDirty(), isFalse);
        expect(queries, isEmpty);
      });
    });

    test('increment() whose extra names one', () {
      return app.run(() async {
        await prepare();
        final before = Map<String, Object?>.of(read.attributes);
        await expectLater(
          read.increment('visits', 1, {'full_name': 'x'}),
          refused('full_name'),
        );
        expect(read.attributes, before);
        expect(read.isDirty(), isFalse);
        expect(queries, isEmpty);
      });
    });

    test('increment() of a model that does not exist', () {
      return app.run(() async {
        await prepare();
        final fresh = Person()..setAttr('id', read.key);
        await expectLater(
          fresh.increment('visits', 1, {'NAME_LENGTH': 1}),
          refused('NAME_LENGTH'),
        );
        expect(fresh.attributes, {'id': read.key});
        expect(queries, isEmpty);
      });
    });

    test('a bulk update(), increment() or decrement()', () {
      return app.run(() async {
        await prepare();
        final query = Person.definition.query().where('id', read.key);
        await expectLater(
          query.update({'first': 'Grace', 'Full_Name': 'x'}),
          refused('Full_Name'),
        );
        await expectLater(
          Person.definition.query().increment('name_length'),
          refused('name_length'),
        );
        await expectLater(
          Person.definition.query().decrement('name_length', 2),
          refused('name_length'),
        );
        expect(queries, isEmpty);
        expect(await query.update({'first': 'Grace'}), 1);
        expect(await Person.definition.query().increment('visits'), 1);
      });
    });
  });

  group('a generated column named another way is refused too:', () {
    late List<String> queries;
    late Person read;

    Future<void> prepare() async {
      final created = await Person.definition.query().create({
        'first': 'Ada',
        'last': 'Lovelace',
      });
      read = (await Person.definition.query().find(created.key!))!;
      queries = <String>[];
      DB.listen((event) => queries.add(event.sql));
    }

    const forms = [
      'people.full_name',
      ' full_name ',
      'full_name->x',
      'app.people.full_name',
      'PEOPLE.Full_Name',
      'meta->x',
      'people.meta->a.b',
    ];

    Matcher refused(String name) => throwsA(
      isA<ArgumentError>().having(
        (e) => '${e.message} ${e.invalidValue}',
        'message',
        allOf(contains(name), contains('generated')),
      ),
    );

    for (final name in forms) {
      test("'$name'", () {
        return app.run(() async {
          await prepare();
          final query = Person.definition.query().where('id', read.key);
          await expectLater(query.update({name: 'x'}), refused(name));
          await expectLater(
            Person.definition.query().increment(name),
            refused(name),
          );
          await expectLater(
            Person.definition.query().decrement(name),
            refused(name),
          );
          await expectLater(read.increment(name), refused(name));
          await expectLater(
            read.increment('visits', 1, {name: 1}),
            refused(name),
          );
          expect(queries, isEmpty);
          expect(read.isDirty(), isFalse);
        });
      });
    }

    for (final name in forms) {
      test("'$name' on a model is ignored and not written", () {
        return app.run(() async {
          await prepare();
          expect(Person.definition.isFillable(name), isFalse);
          expect((Person()..fill({name: 'x'})).attributes, isEmpty);
          // Past the mass assignment.
          read.forceFill({'first': 'Grace', name: 'x'});
          expect(read.getDirty(), {'first': 'Grace'});
          expect(read.isDirty(name), isFalse);
          await read.save();
          expect(queries.single, isNot(contains(RegExp('full_name|meta'))));
          expect(read.attributes.keys, isNot(contains(name)));
          expect(read.replicate().attributes.keys, isNot(contains(name)));
          final made = Person()
            ..forceFill({'first': 'Alan', 'last': 'Turing', name: 'x'});
          await made.save();
          final row = await DB.table('people').where('id', made.key).first();
          expect(row!['full_name'], 'Alan Turing');
        });
      });
    }

    test('a column of another table, or a prefix that is not this '
        "model's table, is not", () {
      return app.run(() async {
        await prepare();
        for (final name in ['others.full_name', 'app.others.meta->x']) {
          await expectLater(
            Person.definition.query().where('id', read.key).update({name: 'x'}),
            throwsA(isNot(isA<ArgumentError>())),
            reason: name,
          );
        }
      });
    });
  });

  test('a save with no changes at all writes nothing and keeps what was '
      'read', () {
    return app.run(() async {
      final created = await Person.definition.query().create({
        'first': 'Ada',
        'last': 'Lovelace',
      });
      final read = (await Person.definition.query().find(created.key!))!;
      final queries = <String>[];
      DB.listen((event) => queries.add(event.sql));
      expect(await read.save(), isTrue);
      expect(queries, isEmpty);
      expect(read.getChanges(), isEmpty);
      expect(read['full_name'], 'Ada Lovelace');
      expect(read['name_length'], 3);
      expect(read.isDirty(), isFalse);
    });
  });

  test('a generated column set by a saving, creating or updating observer '
      'is neither written nor kept', () {
    return app.run(() async {
      final queries = <String>[];
      DB.listen((event) => queries.add(event.sql));
      final person = ObservedPerson()
        ..setAttr('first', 'Ada')
        ..setAttr('last', 'Lovelace');
      expect(await person.save(), isTrue);
      expect(person.hasAttribute('full_name'), isFalse);
      expect(person.hasAttribute('name_length'), isFalse);
      expect(person.attributes.keys, unorderedEquals(['id', 'first', 'last']));

      final read = (await ObservedPerson.definition.query().find(person.key!))!
        ..setAttr('first', 'Grace');
      expect(await read.save(), isTrue);
      expect(read['full_name'], 'Ada Lovelace', reason: 'as read');
      expect(read['name_length'], 3, reason: 'as read');
      expect(read.getChanges(), {'first': 'Grace'});
      final writes = queries.where(
        (sql) => RegExp('^(insert|update)', caseSensitive: false).hasMatch(sql),
      );
      expect(writes, hasLength(2));
      for (final sql in writes) {
        expect(sql.toLowerCase(), isNot(contains('full_name')));
        expect(sql.toLowerCase(), isNot(contains('name_length')));
      }
    });
  });

  test('a generated column set by a created, updated or saved observer is '
      'not kept, and those observers see the one read', () {
    return app.run(() async {
      LatePerson.saw.clear();
      final person = LatePerson()
        ..setAttr('first', 'Ada')
        ..setAttr('last', 'Lovelace')
        ..setAttr('full_name', 'written');
      expect(await person.save(), isTrue);
      // The save drops one before its observers run.
      expect(LatePerson.saw, [('created', null), ('saved', 'from created')]);
      expect(person.hasAttribute('full_name'), isFalse);
      expect(person.original.containsKey('full_name'), isFalse);

      LatePerson.saw.clear();
      final read = (await LatePerson.definition.query().find(person.key!))!
        ..setAttr('first', 'Grace')
        ..setAttr('full_name', 'written');
      expect(await read.save(), isTrue);
      expect(LatePerson.saw, [
        ('updated', 'Ada Lovelace'),
        ('saved', 'from updated'),
      ]);
      expect(read['full_name'], 'Ada Lovelace', reason: 'as read');
      expect(read.original['full_name'], 'Ada Lovelace', reason: 'as read');

      // A save with nothing to write.
      LatePerson.saw.clear();
      read.setAttr('full_name', 'written');
      expect(await read.save(), isTrue);
      expect(LatePerson.saw, [('saved', 'Ada Lovelace')]);
      expect(read['full_name'], 'Ada Lovelace', reason: 'as read');
    });
  });

  test('saveQuietly() leaves them out and drops them too', () {
    return app.run(() async {
      final person = Person()
        ..setAttr('first', 'Ada')
        ..setAttr('last', 'Lovelace')
        ..setAttr('full_name', 'written');
      expect(await person.saveQuietly(), isTrue);
      expect(person.hasAttribute('full_name'), isFalse);
      final read = (await Person.definition.query().find(person.key!))!
        ..setAttr('first', 'Grace')
        ..setAttr('name_length', 99);
      expect(await read.saveQuietly(), isTrue);
      expect(read['name_length'], 3);
      expect(read.getChanges(), {'first': 'Grace'});
      final row = await DB.table('people').where('id', person.key).first();
      expect(row!['name_length'], 5);
    });
  });

  test('a save that throws after its SQL wrote no generated value, and the '
      'next save drops one set again', () {
    return app.run(() async {
      final created = await Person.definition.query().create({
        'first': 'Ada',
        'last': 'Lovelace',
      });
      final read = (await ObservedPerson.definition.query().find(created.key!))!
        ..setAttr('first', 'Grace');
      ObservedPerson.throwOnUpdated = true;
      await expectLater(read.save(), throwsStateError);
      var row = await DB.table('people').where('id', created.key).first();
      expect(row!['first'], 'Grace', reason: 'the update ran');
      expect(row['name_length'], 5, reason: 'computed, not written');
      expect(read['name_length'], 3, reason: 'not kept');

      read
        ..setAttr('last', 'Hopper')
        ..setAttr('full_name', 'written');
      expect(await read.save(), isTrue);
      expect(read['full_name'], 'Ada Lovelace', reason: 'as read, dropped');
      row = await DB.table('people').where('id', created.key).first();
      expect(row!['full_name'], 'Grace Hopper');
    });
  });
}
