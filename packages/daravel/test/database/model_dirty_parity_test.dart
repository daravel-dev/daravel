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

/// Keeps milliseconds.
final class Precise extends Model {
  static final ModelDefinition<Precise> definition = ModelDefinition<Precise>(
    table: 'stamped',
    factory: Precise.new,
    guarded: [],
    casts: {'seen_at': Cast.dateTime},
    dateFormat: 'Y-m-d H:i:s.v',
  );

  @override
  ModelDefinition<Precise> get modelDefinition => definition;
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

final class Typed extends Model {
  static final ModelDefinition<Typed> definition = ModelDefinition<Typed>(
    table: 'typed',
    factory: Typed.new,
    softDeletes: true,
    guarded: [],
    casts: {
      'count': Cast.integer,
      'price': Cast.decimal,
      'amount': Cast.decimalString(2),
      'flag': Cast.boolean,
      'meta': Cast.json,
      'seen_at': Cast.dateTime,
      'day': Cast.date,
      'vec': Cast.vector,
    },
  );

  @override
  ModelDefinition<Typed> get modelDefinition => definition;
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

/// What `created`, `updated` and `saved` observers saw of an [Ordered]
/// model, in order.
final orderSaw = <Map<String, Object?>>[];

final class OrderedObserver extends ModelObserver<Ordered> {
  const OrderedObserver();

  void _see(String event, Ordered model) => orderSaw.add({
    'event': event,
    'isDirty': model.isDirty(),
    'original': Map.of(model.original),
    'changes': Map.of(model.getChanges()),
  });

  @override
  FutureOr<bool?> created(Ordered model) {
    _see('created', model);
    return null;
  }

  @override
  FutureOr<bool?> updated(Ordered model) {
    _see('updated', model);
    return null;
  }

  @override
  FutureOr<bool?> saved(Ordered model) {
    _see('saved', model);
    return null;
  }
}

final class Ordered extends Model {
  static final ModelDefinition<Ordered> definition = ModelDefinition<Ordered>(
    table: 'probes',
    factory: Ordered.new,
    timestamps: false,
    guarded: [],
    observers: const [OrderedObserver()],
  );

  @override
  ModelDefinition<Ordered> get modelDefinition => definition;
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
    await db.statement(
      'CREATE TABLE typed (id INTEGER PRIMARY KEY AUTOINCREMENT, price, '
      'created_at, updated_at, deleted_at)',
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
    test('the created, updated and saved observers run before the original '
        'is synced, as in Laravel\'s finishSave', () async {
      orderSaw.clear();
      final model = await Ordered.definition.query(db: db).create({'hits': 1});
      expect(orderSaw, [
        {
          'event': 'created',
          'isDirty': true,
          'original': <String, Object?>{},
          'changes': <String, Object?>{},
        },
        {
          'event': 'saved',
          'isDirty': true,
          'original': <String, Object?>{},
          'changes': <String, Object?>{},
        },
      ]);
      expect(model.isDirty(), isFalse);
      expect(model.original, {'hits': 1, 'id': 1});

      orderSaw.clear();
      model.setAttr('hits', 2);
      await model.save();
      expect(orderSaw, [
        {
          'event': 'updated',
          'isDirty': true,
          'original': {'hits': 1, 'id': 1},
          'changes': {'hits': 2},
        },
        {
          'event': 'saved',
          'isDirty': true,
          'original': {'hits': 1, 'id': 1},
          'changes': {'hits': 2},
        },
      ]);
      expect(model.isDirty(), isFalse);
      expect(model.original['hits'], 2);

      // A save that writes nothing leaves the original as the row holds it,
      // where Laravel takes the other form for it.
      orderSaw.clear();
      model.setAttr('hits', '2');
      await model.save();
      expect(orderSaw.single['event'], 'saved');
      expect(orderSaw.single['isDirty'], isFalse);
      expect(model.original['hits'], 2);
    });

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

  group("isDirty() compares as Laravel's originalIsEquivalent", () {
    // Each case: the value read, the value set, whether it is dirty, as
    // Laravel 12 answers (the conformance fixtures hold the same).
    void expectDirty(String key, Object? read, Object? set, bool dirty) {
      final model = Typed.definition.hydrate({'id': 1, key: read});
      model.setAttr(key, set);
      expect(
        model.isDirty(key),
        dirty,
        reason:
            '$key read as ${jsonEncode('$read')} '
            '(${read.runtimeType}), set to $set (${set.runtimeType})',
      );
      expect(model.getDirty().containsKey(key), dirty, reason: 'getDirty');
      expect(model.isDirty(), dirty, reason: 'isDirty()');
    }

    test('without a cast, numbers compare by their text', () {
      expectDirty('hits', 5, '5', false);
      expectDirty('hits', 5, 5.0, false);
      expectDirty('hits', 5, '5.0', true);
      expectDirty('hits', 5, ' 5', true);
      expectDirty('hits', 5, '05', true);
      expectDirty('hits', 1.5, '1.5', false);
      expectDirty('hits', 1.5, '1.50', true);
      // A float is written with an exponent from 1e15 on and under 1e-4, as
      // PHP's (string) does.
      expectDirty('hits', 1e15, '1.0E+15', false);
      expectDirty('hits', 1e15, '1000000000000000', true);
      expectDirty('hits', 0.00001, '1.0E-5', false);
      expectDirty('hits', 0.0001, '0.0001', false);
      // Laravel answers dirty for this one, and clean for the next two:
      // PHP's (string) keeps 14 digits. Every digit counts here, so a
      // change is never taken for none.
      expectDirty('hits', 1e14, '100000000000000', false);
      expectDirty('hits', 0.1 + 0.2, '0.3', true);
      expectDirty('hits', 12345678901234.5, 12345678901234, true);
      // INF and NAN are floats to PHP, but not numeric text.
      expectDirty('hits', double.infinity, 'INF', true);
      // Text that is not a number compares as it is.
      expectDirty('hits', 'abc', 'abc', false);
      expectDirty('hits', 'abc', 'abc ', true);
      expectDirty('hits', true, '1', true);
      expectDirty('hits', 5, null, true);
      expectDirty('hits', null, null, false);
      expectDirty('hits', null, 0, true);
    });

    test('an integer cast compares the integers', () {
      expectDirty('count', '5', 5, false);
      expectDirty('count', '5', '5', false);
      expectDirty('count', '5', 6, true);
      // As read: an integer cast over a stored 5.5 is 5.
      expectDirty('count', 5.5, 5, false);
    });

    test('a float cast compares within 4 PHP_FLOAT_EPSILON', () {
      expectDirty('price', 1.5, '1.5', false);
      expectDirty('price', 1.5, 1.5000000000000002, false);
      expectDirty('price', 0.1 + 0.2, 0.3, false);
      expectDirty('price', 1.5, 1.6, true);
      expectDirty('price', 1.0, 1.000000000000001, true);
      expectDirty('price', '1.50', 1.5, false);
      expectDirty('price', null, 0, true);
      expectDirty('price', null, null, false);
      expectDirty('price', 0.0, -0.0, false);
    });

    test('a float cast sees a change near zero, which Laravel loses', () {
      expectDirty('price', 0.0, 1e-16, true);
      expectDirty('price', 1e-16, 0, true);
      expectDirty('price', '0.000000000000000001', 5e-18, true);
      expectDirty('price', '0.000000000000000001', 1e-18, false);
    });

    test('changes of a float under the tolerance add up to one that is '
        'written', () async {
      await db.table('typed').insert({'id': 1, 'price': 1.0});
      final model = (await Typed.definition.query(db: db).find(1))!;
      const step = 2.220446049250313e-16;
      for (var i = 1; i <= 8; i++) {
        model.setAttr('price', 1.0 + i * step);
        await model.save();
      }
      final row = await db.table('typed').first();
      final written = row!['price']! as double;
      expect(written, isNot(1.0));
      expect((1.0 + 8 * step) - written, lessThan(4 * step));
    });

    test('a decimal cast compares at its scale', () {
      expectDirty('amount', 1.5, '1.50', false);
      expectDirty('amount', '1.5', 1.5, false);
      // Past the scale is not a change: both are "1.50" at 2 places.
      expectDirty('amount', 1.5, '1.501', false);
      expectDirty('amount', 1.5, '1.51', true);
    });

    test('a boolean cast compares the booleans', () {
      expectDirty('flag', 1, true, false);
      expectDirty('flag', 1, '1', false);
      expectDirty('flag', 1, false, true);
      expectDirty('flag', 0, false, false);
      expectDirty('flag', 0, '', false);
      expectDirty('flag', 't', true, false);
    });

    test('a json cast compares decoded, keys in order, as PHP arrays', () {
      expectDirty('meta', '{"a": 1, "b": 2}', {'a': 1, 'b': 2}, false);
      // PHP's === wants the same order: another order is a change.
      expectDirty('meta', '{"a":1,"b":2}', {'b': 2, 'a': 1}, true);
      expectDirty('meta', '{"a":{"x":1,"y":2}}', {
        'a': {'y': 2, 'x': 1},
      }, true);
      // And the same kind of number: 1.0 is not 1.
      expectDirty('meta', '{"a":1.0}', {'a': 1}, true);
      expectDirty('meta', '[1, 2]', [1, 2], false);
      expectDirty('meta', '[1,2]', [2, 1], true);
      expectDirty('meta', 'null', null, true);
      expectDirty('meta', null, 'null', true);
      expectDirty('meta', '{', '[', true);
    });

    test('a date compares as the column stores it', () {
      expectDirty(
        'seen_at',
        '2026-01-02 03:04:05.000000',
        DateTime.utc(2026, 1, 2, 3, 4, 5),
        false,
      );
      expectDirty(
        'seen_at',
        '2026-01-02T03:04:05Z',
        DateTime.utc(2026, 1, 2, 3, 4, 5),
        false,
      );
      // Within the second the column keeps, as Laravel's Y-m-d H:i:s.
      expectDirty(
        'seen_at',
        '2026-01-02 03:04:05',
        DateTime.utc(2026, 1, 2, 3, 4, 5, 123),
        false,
      );
      expectDirty(
        'seen_at',
        '2026-01-02 03:04:05',
        DateTime.utc(2026, 1, 2, 3, 4, 6),
        true,
      );
      expectDirty(
        'day',
        '2026-01-02 00:00:00',
        DateTime.utc(2026, 1, 2),
        false,
      );
      // The timestamps and deleted_at are dates without a cast.
      for (final key in ['created_at', 'updated_at', 'deleted_at']) {
        expectDirty(
          key,
          '2026-01-02 03:04:05.000000',
          DateTime.utc(2026, 1, 2, 3, 4, 5),
          false,
        );
        expectDirty(
          key,
          '2026-01-02 03:04:05',
          DateTime.utc(2026, 1, 2, 3, 4, 6),
          true,
        );
      }
      // Text that is no date is a change, not an error, on either side or
      // on both.
      expectDirty('seen_at', 'soon', DateTime.utc(2026), true);
      expectDirty('seen_at', DateTime.utc(2026), 'soon', true);
      expectDirty('seen_at', 'soon', 'later', true);
      expectDirty('day', 'soon', 'later', true);
      expectDirty('updated_at', 'soon', 'later', true);
      expectDirty('seen_at', 'soon', 'soon', false);
    });

    test('a timestamp without a cast compares to the microsecond', () {
      final instant = DateTime.utc(2026, 1, 2, 3, 4, 5, 123, 456);
      final next = instant.add(const Duration(microseconds: 1));
      expectDirty('updated_at', instant, next, true);
      expectDirty('updated_at', instant, instant.toLocal(), false);
      expectDirty('updated_at', instant, '2026-01-02 03:04:05', true);
      expectDirty('updated_at', '2026-01-02 03:04:05.123456', instant, false);
    });

    test('a datetime cast compares by the second it writes, before 1970 '
        'too', () {
      const second = Duration(seconds: 1);
      const micro = Duration(microseconds: 1);
      for (final instant in [
        DateTime.utc(2026, 1, 2, 3, 4, 5),
        DateTime.utc(1970),
        DateTime.utc(1969, 12, 31, 23, 59, 59),
        DateTime.utc(1969, 12, 31, 23, 59, 58),
      ]) {
        final last = instant.add(second - micro);
        expectDirty('seen_at', last, instant, false);
        expectDirty('seen_at', instant, last, false);
        expectDirty('seen_at', instant, last.toLocal(), false);
        expectDirty('seen_at', instant, instant.add(second), true);
        expectDirty('seen_at', instant.subtract(micro), instant, true);
      }
    });

    test('numbers in a date column compare as numbers', () {
      for (final key in ['seen_at', 'updated_at', 'deleted_at']) {
        // The same second, were they epochs in milliseconds.
        expectDirty(key, 1767323045000, 1767323045999, true);
        expectDirty(key, 1767323045000, '1767323045000', false);
        expectDirty(key, 1.5, 2.5, true);
        expectDirty(key, 1767323045000, '2026-01-02 03:04:05', true);
      }
    });

    test('a value the cast cannot read is a change, not an error', () async {
      for (final stored in ['{}', 'null', '["a"]', 'x']) {
        final model = Typed.definition.hydrate({'id': 1, 'vec': stored}, db: db)
          ..setAttr('vec', [1.0]);
        expect(model.isDirty(), isTrue, reason: stored);
        expect(model.getDirty().keys, ['vec'], reason: stored);
      }
      expectDirty('amount', 'x', 1, true);
    });

    test("a date compares in the model's dateFormat", () {
      bool dirty(String key, Object? read, Object? set) =>
          (Precise.definition.hydrate({
            'id': 1,
            key: read,
          })..setAttr(key, set)).isDirty(key);
      // The date cast, and a timestamp without a cast.
      for (final key in ['seen_at', 'updated_at']) {
        final instant = DateTime.utc(2026, 1, 2, 3, 4, 5, 123);
        expect(dirty(key, '2026-01-02 03:04:05.123', instant), isFalse);
        expect(dirty(key, '2026-01-02 03:04:05.123000', instant), isFalse);
        expect(dirty(key, '2026-01-02 03:04:05.124', instant), isTrue);
        expect(dirty(key, '2026-01-02 03:04:05', instant), isTrue);
        // Below the millisecond the format writes.
        expect(
          dirty(
            key,
            '2026-01-02 03:04:05.123',
            instant.add(const Duration(microseconds: 456)),
          ),
          isFalse,
        );
      }
    });

    test('a save within the second stamps updated_at when dateFormat keeps '
        'the fraction', () async {
      final start = DateTime.utc(2026, 1, 2, 3, 4, 5, 100);
      addTearDown(Clock.restore);
      Clock.fake(start);
      final model = await Precise.definition.query(db: db).create({
        'name': 'a',
      });
      Clock.fake(start.add(const Duration(milliseconds: 50)));
      await model.update({'name': 'b'});
      expect(model.getChanges().keys, unorderedEquals(['name', 'updated_at']));
      final row = await db.table('stamped').first();
      expect(row!['created_at'], '2026-01-02 03:04:05.100');
      expect(row['updated_at'], '2026-01-02 03:04:05.150');
    });

    test('an attribute the original does not hold is dirty', () {
      final model = Typed.definition.hydrate({'id': 1});
      model.setAttr('hits', null);
      expect(model.isDirty('hits'), isTrue);
    });
  });
}
