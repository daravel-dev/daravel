import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// The model's dirty and original state as Laravel's (#851), one case per
// difference the conformance fixtures found.

final class Probe extends Model {
  static final ModelDefinition<Probe> definition = ModelDefinition<Probe>(
    table: 'probes',
    factory: Probe.new,
    timestamps: false,
    guarded: [],
    casts: {'amount': Cast.decimalString(2), 'doc': Cast.json},
  );

  @override
  ModelDefinition<Probe> get modelDefinition => definition;
}

final class Stamped extends Model {
  static final ModelDefinition<Stamped> definition = ModelDefinition<Stamped>(
    table: 'stamped',
    factory: Stamped.new,
    guarded: [],
  );

  @override
  ModelDefinition<Stamped> get modelDefinition => definition;
}

final class SoftProbe extends Model {
  static final ModelDefinition<SoftProbe> definition =
      ModelDefinition<SoftProbe>(
        table: 'probes',
        factory: SoftProbe.new,
        timestamps: false,
        softDeletes: true,
        guarded: [],
      );

  @override
  ModelDefinition<SoftProbe> get modelDefinition => definition;
}

/// What a `created` observer saw of a [Watched] model.
final createdSaw = <Object>[];

final class WatchedObserver extends ModelObserver<Watched> {
  const WatchedObserver();

  @override
  FutureOr<bool?> created(Watched model) {
    createdSaw.add({
      'changes': model.getChanges(),
      'wasChanged': model.wasChanged(),
    });
    return null;
  }
}

final class Watched extends Model {
  static final ModelDefinition<Watched> definition = ModelDefinition<Watched>(
    table: 'probes',
    factory: Watched.new,
    timestamps: false,
    guarded: [],
    observers: const [WatchedObserver()],
  );

  @override
  ModelDefinition<Watched> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;
  ModelQuery<Probe> probes() => Probe.definition.query(db: db);
  Future<Map<String, Object?>?> row(Object id) =>
      db.table('probes').where('id', id).first();

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    // No declared types: SQLite keeps each value as it was bound, so a
    // number written as text stays text.
    await db.statement(
      'CREATE TABLE probes (id INTEGER PRIMARY KEY AUTOINCREMENT, hits, '
      'amount, doc)',
    );
    await db.statement(
      'CREATE TABLE stamped (id INTEGER PRIMARY KEY AUTOINCREMENT, name, '
      'created_at, updated_at)',
    );
  });

  tearDown(() => db.closeAll());

  group('increment()', () {
    test('adds to a number held as text, as PHP does', () async {
      await db.table('probes').insert({'hits': '5'});
      final probe = (await probes().find(1))!;
      expect(probe.getAttr<Object?>('hits'), '5');
      await probe.increment('hits');
      // An integer, as `"5" + 1` is in PHP.
      expect(probe.getAttr<Object?>('hits'), allOf(isA<int>(), 6));
      expect(probe.isDirty(), isFalse);
      expect(probe.getChanges(), {'hits': 6});
      expect((await row(1))!['hits'], 6);
      await probe.decrement('hits', 2);
      expect(probe.getAttr<Object?>('hits'), 4);
      // Text with a fraction, and around spaces, as PHP reads it.
      await db.table('probes').insert({'hits': ' 1.5 '});
      final half = (await probes().find(2))!;
      await half.increment('hits');
      expect(half.getAttr<Object?>('hits'), 2.5);
    });

    test('adds to a Cast.decimalString value, which reads as text', () async {
      await db.table('probes').insert({'amount': '1.50'});
      final probe = (await probes().find(1))!;
      expect(probe.getAttr<Object?>('amount'), '1.50');
      await probe.increment('amount');
      // The cast writes what is set at its scale.
      expect(probe.getAttr<Object?>('amount'), '2.50');
      expect(probe.isDirty(), isFalse);
      expect(probe.getChanges(), {'amount': '2.50'});
      expect((await row(1))!['amount'], 2.5);
    });

    test('of a model that does not exist and has no key throws, and '
        'writes nothing', () async {
      await db.table('probes').insert({'hits': 1});
      final probe = probes().make({'hits': 10});
      await expectLater(
        probe.increment('hits'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('save it first'),
          ),
        ),
      );
      // The model stays as it was: unsaved, its value dirty.
      expect(probe.exists, isFalse);
      expect(probe.getAttr<Object?>('hits'), 10);
      expect(probe.getDirty(), {'hits': 10});
      expect((await row(1))!['hits'], 1);
    });

    test('reads text as PHP does: an exponent, a sign, a bare point, its '
        'white space; by any amount', () async {
      final cases = <(String, num, num)>[
        ('1e3', 1, 1001.0),
        ('+5', 1, 6),
        ('.5', 1, 1.5),
        ('5.', 1, 6.0),
        ('5 \t\n\r\v\f', 1, 6),
        (' \t5', -2, 3),
        ('-5', -1, -6),
        ('7', 0.5, 7.5),
      ];
      for (final (index, (text, amount, expected)) in cases.indexed) {
        await db.table('probes').insert({'hits': text});
        final probe = (await probes().find(index + 1))!;
        await probe.increment('hits', amount);
        final value = probe.getAttr<Object?>('hits');
        expect(value, expected, reason: '"$text" + $amount');
        expect(value.runtimeType, expected.runtimeType, reason: text);
      }
    });

    test('adds to a Cast.decimalString value exactly, and rounds as the '
        'cast does', () async {
      final cases = <(String, num, String)>[
        // Past the places: half up, as the cast rounds what is set.
        ('1.50', 0.005, '1.51'),
        ('1.50', 0.004, '1.50'),
        ('-1.50', -0.005, '-1.51'),
        // Digits a double does not hold.
        ('123456789012345678.50', 1, '123456789012345679.50'),
        // An amount a double writes with an exponent.
        ('0.00', 1e-7, '0.00'),
        ('0.00', 1e21, '1000000000000000000000.00'),
        ('2.00', -3, '-1.00'),
      ];
      for (final (index, (text, amount, expected)) in cases.indexed) {
        await db.table('probes').insert({'amount': text});
        final probe = (await probes().find(index + 1))!;
        await probe.increment('amount', amount);
        expect(
          probe.getAttr<Object?>('amount'),
          expected,
          reason: '$text + $amount',
        );
        expect(probe.original['amount'], expected, reason: 'synced');
        expect(probe.isDirty(), isFalse);
      }
    });

    test('of a model that does not exist but holds a key reads the value '
        'before it writes', () async {
      await db.table('probes').insert({'hits': '5'});
      await db.table('probes').insert({'hits': 'many'});
      final five = probes().make({'id': 1, 'hits': '5'});
      expect(five.exists, isFalse);
      await five.increment('hits');
      expect(five.getAttr<Object?>('hits'), allOf(isA<int>(), 6));
      expect((await row(1))!['hits'], 6);
      final many = probes().make({'id': 2, 'hits': 'many'});
      await expectLater(many.increment('hits'), throwsArgumentError);
      expect(many.getAttr<Object?>('hits'), 'many');
      expect((await row(2))!['hits'], 'many', reason: 'nothing written');
    });

    test('of text that is not a number throws, and the row is left as it '
        'was', () async {
      // Hexadecimal, NaN and Infinity are not numbers to PHP, though Dart's
      // parsers take them; neither is a digit separator, white space PHP
      // does not skip (no-break space, ideographic space, BOM), nor text
      // that only starts as a number ("5abc", which PHP adds to with a
      // warning).
      final texts = [
        'many',
        '0x1A',
        'NaN',
        'Infinity',
        '1_000',
        '5\u00a0',
        '\u30005',
        // After the digit: UTF-8 decoding drops a leading BOM on read.
        '5\ufeff',
        '5abc',
      ];
      for (final (index, text) in texts.indexed) {
        await db.table('probes').insert({'hits': text});
        final probe = (await probes().find(index + 1))!;
        await expectLater(
          probe.increment('hits'),
          throwsA(
            isA<ArgumentError>().having(
              (e) => '${e.message}',
              'message',
              contains('not a number'),
            ),
          ),
          reason: text,
        );
        expect(probe.getAttr<Object?>('hits'), text);
        expect(probe.attributes, {
          'id': index + 1,
          'hits': text,
          'amount': null,
          'doc': null,
        });
        expect(probe.original, probe.attributes, reason: 'original untouched');
        expect(probe.isDirty(), isFalse);
        expect((await row(index + 1))!['hits'], text);
      }
    });
  });

  group('a json cast', () {
    test('stores text that is not JSON as a JSON string, and reads it '
        'back', () async {
      await db.table('probes').insert({'doc': null});
      final probe = (await probes().find(1))!;
      probe.setAttr('doc', 'hello');
      expect(probe.getDirty(), {'doc': '"hello"'});
      expect(probe.getAttr<Object?>('doc'), 'hello');
      await probe.save();
      expect((await row(1))!['doc'], '"hello"');
      expect((await probes().find(1))!.getAttr<Object?>('doc'), 'hello');
      // Text that only starts as JSON is not JSON either.
      probe.setAttr('doc', '{"a":');
      expect(probe.getAttr<Object?>('doc'), '{"a":');
    });

    test('keeps text that is JSON as the JSON it is', () {
      final probe = Probe()..setAttr('doc', '[1,2]');
      expect(probe.attributes['doc'], '[1,2]');
      expect(probe.getAttr<Object?>('doc'), [1, 2]);
      probe.setAttr('doc', {'a': 1});
      expect(probe.attributes['doc'], '{"a":1}');
      // Text that is JSON is read as JSON, a scalar too: a string that
      // must stay a string is encoded by the caller (jsonEncode).
      for (final (text, read) in <(String, Object?)>[
        ('123', 123),
        ('true', true),
        ('null', null),
        ('"x"', 'x'),
      ]) {
        probe.setAttr('doc', text);
        expect(probe.getAttr<Object?>('doc'), read, reason: text);
      }
      probe.setAttr('doc', jsonEncode('123'));
      expect(probe.getAttr<Object?>('doc'), '123');
      // The empty string stays empty, and reads as null, as before.
      probe.setAttr('doc', '');
      expect(probe.attributes['doc'], '');
      expect(probe.getAttr<Object?>('doc'), isNull);
    });
  });

  group('save()', () {
    test('that inserts stamps a timestamp only when it was not set, as '
        'Laravel does: one set to null stays null', () async {
      final stamped = Stamped.definition.query(db: db);
      final created = stamped.make({'name': 'Ann'})
        ..setAttr('created_at', null);
      await created.save();
      expect(created.attributes['created_at'], isNull);
      expect(created.attributes['updated_at'], isNotNull);
      final updated = stamped.make({'name': 'Bo'})..setAttr('updated_at', null);
      await updated.save();
      expect(updated.attributes['updated_at'], isNull);
      expect(updated.attributes['created_at'], isNotNull);
      final rows = await db.table('stamped').orderBy('id').get();
      expect(
        rows.map((r) => [r['created_at'] == null, r['updated_at'] == null]),
        [
          [true, false],
          [false, true],
        ],
      );
      // Not set at all: both stamped.
      final plain = await stamped.create({'name': 'Cy'});
      expect(plain.attributes['created_at'], isNotNull);
      expect(plain.attributes['updated_at'], isNotNull);
    });

    test('that inserts leaves the changes as they were, as Laravel does: '
        'none for a new model, in a created observer too', () async {
      createdSaw.clear();
      final probe = await Watched.definition.query(db: db).create({'hits': 1});
      expect(probe.wasRecentlyCreated, isTrue);
      expect(probe.getChanges(), isEmpty);
      expect(probe.wasChanged(), isFalse);
      expect(probe.wasChanged('hits'), isFalse);
      expect(createdSaw, [
        {'changes': <String, Object?>{}, 'wasChanged': false},
      ]);
      // The first update reports what it wrote.
      probe.setAttr('hits', 2);
      await probe.save();
      expect(probe.getChanges(), {'hits': 2});
    });

    test('that writes nothing keeps the changes of the save before it, as '
        'Laravel does', () async {
      final probe = await probes().create({'hits': 1});
      probe.setAttr('hits', 2);
      await probe.save();
      expect(probe.getChanges(), {'hits': 2});
      // Nothing dirty: no write, and getChanges() still tells what the
      // last write changed.
      expect(await probe.save(), isTrue);
      expect(probe.getChanges(), {'hits': 2});
      expect(probe.wasChanged('hits'), isTrue);
    });
  });

  group('replicate()', () {
    test('copies deleted_at of a model without soft deletes, as any other '
        'column, and the through key alias is left out', () {
      final probe = Probe.definition.hydrate({
        'id': 1,
        'hits': 5,
        'deleted_at': '2025-01-01 00:00:00',
        'laravel_through_key': 9,
      });
      final copy = probe.replicate();
      expect(copy.attributes, {'hits': 5, 'deleted_at': '2025-01-01 00:00:00'});
      expect(copy.exists, isFalse);
      // A soft-deleting model's copy is not born trashed.
      final soft = SoftProbe.definition.hydrate({
        'id': 1,
        'hits': 5,
        'deleted_at': '2025-01-01 00:00:00',
      });
      expect(soft.replicate().attributes, {'hits': 5});
    });

    test('copies the loaded relations, shallow: the same related models, '
        'in a map of its own', () {
      final probe = Probe.definition.hydrate({'id': 1, 'hits': 5});
      final owner = Probe.definition.hydrate({'id': 2});
      final posts = <Probe>[
        Probe.definition.hydrate({'id': 3}),
      ];
      probe
        ..setRelation('owner', owner)
        ..setRelation('posts', posts);
      final copy = probe.replicate();
      // The maps are apart, before either was read as a whole: a relation
      // set on one is not on the other.
      probe.setRelation('later', 2);
      expect(copy.relationLoaded('later'), isFalse);
      copy.setRelation('extra', 1);
      expect(probe.relationLoaded('extra'), isFalse);
      expect(copy.relations.keys, ['owner', 'posts', 'extra']);
      expect(identical(copy.related<Probe>('owner'), owner), isTrue);
      expect(identical(copy.related<List<Probe>>('posts'), posts), isTrue);
      copy.setRelation('owner', null);
      expect(identical(probe.related<Probe>('owner'), owner), isTrue);
    });
  });
}
