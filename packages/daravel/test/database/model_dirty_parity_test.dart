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

    test('of text that is not a number throws, and the row is left as it '
        'was', () async {
      // Hexadecimal, NaN and Infinity are not numbers to PHP, though Dart's
      // parsers take them.
      final texts = ['many', '0x1A', 'NaN', 'Infinity'];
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
      // The empty string stays empty, and reads as null, as before.
      probe.setAttr('doc', '');
      expect(probe.attributes['doc'], '');
      expect(probe.getAttr<Object?>('doc'), isNull);
    });
  });
}
