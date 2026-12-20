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
    generated: const ['full_name', 'name_length'],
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
        generated: const ['full_name', 'name_length'],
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
        generated: const ['full_name', 'name_length'],
      );
  @override
  ModelDefinition<GuardedPerson> get modelDefinition => definition;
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
        'last TEXT NOT NULL, '
        "full_name TEXT GENERATED ALWAYS AS (first || ' ' || last) VIRTUAL, "
        'name_length INTEGER GENERATED ALWAYS AS (length(first)) STORED)',
      ),
    );
  });

  tearDown(() async {
    Model.preventSilentlyDiscardingAttributes = false;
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
      expect(queries.where((sql) => sql.startsWith('update')), isEmpty);
    });
  });
}
