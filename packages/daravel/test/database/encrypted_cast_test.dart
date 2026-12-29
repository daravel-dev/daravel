import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// What a Laravel application stores for `encrypted` ('5105 1051 0510 5100 é')
// and `encrypted:array` (['city' => 'Ubud', 'tags' => ['a/b', 1.5]]) with the
// key of the bytes 1 to 32, made with OpenSSL by the steps of
// `Illuminate\Encryption\Encrypter::encrypt($value, false)`.
const _card =
    'eyJpdiI6IkVSRVJFUkVSRVJFUkVSRVJFUkVSRVE9PSIsInZhbHVlIjoiMHRneUZMWVc2'
    'Qlg2eWVlZnJZQTdCVWFFcSsxVFE4WC9hbHp3ais2WWxJQT0iLCJtYWMiOiI0NjhlNzk0'
    'NDM1YWFhZGZjOGUwNDQxNjdmMzk4ODVmOWU5N2FhMzhiZmUzNTI3MTQ5ZmY3ZTczNjdh'
    'MTUzNDY5IiwidGFnIjoiIn0=';
const _prefs =
    'eyJpdiI6IkVoSVNFaElTRWhJU0VoSVNFaElTRWc9PSIsInZhbHVlIjoiRHUxeC9OM0E2'
    'V1VaVi9Hb0h6UUx4L2NSd0JiVHRSUXNJQzV0bS9TSDRjaExMUnB2a2Jyd1VPQTFrZjZS'
    'M2tnaSIsIm1hYyI6IjJhYjQxYmE1YWNmODNjZjdhN2NmMmJlMGRiYmQ3NjExMzM4YjM4'
    'MTc0ZWM2OGYzZmVhMDE3OTdjOGIxNTU4ODciLCJ0YWciOiIifQ==';

/// As [_card], by `APP_CIPHER=AES-256-GCM`.
const _cardGcm =
    'eyJpdiI6IkV4TVRFeE1URXhNVEV4TVQiLCJ2YWx1ZSI6IjBNRjF2R0RqZ0V4TlZGM0pw'
    'alE0aXI0c1U4a2RzUT09IiwibWFjIjoiIiwidGFnIjoid3JFbzhxSWpLTE12SHlsQjVo'
    'aXVYQT09In0=';

/// 'kept', by the key 09 07 07 ...
const _kept =
    'eyJpdiI6IkZCUVVGQlFVRkJRVUZCUVVGQlFVRkE9PSIsInZhbHVlIjoia3V4ZXUvNk5C'
    'RFJRR3cvZy9YL3FsQT09IiwibWFjIjoiZDI0YmVlNTc4YTc0MTRmZGIwMjc2YmIwNmZi'
    'NWRkZmYwYTFmZmEwNjg1MDQ1YjZhOWRhOGVmYTM1OTY2MjkzZCIsInRhZyI6IiJ9';

final _key = 'base64:${base64.encode([for (var i = 1; i <= 32; i++) i])}';
final _oldKey = 'base64:${base64.encode([9, ...List.filled(31, 7)])}';

final class Patient extends Model {
  static final ModelDefinition<Patient> definition = ModelDefinition<Patient>(
    table: 'patients',
    factory: Patient.new,
    timestamps: false,
    fillable: ['name', 'card', 'prefs'],
    casts: {'card': Cast.encrypted, 'prefs': Cast.encryptedJson},
  );

  @override
  ModelDefinition<Patient> get modelDefinition => definition;

  static ModelQuery<Patient> query() => definition.query();
}

/// A [Patient] of every column, by any name, with a number to raise.
final class Vault extends Model {
  static int updates = 0;

  static final ModelDefinition<Vault> definition = ModelDefinition<Vault>(
    table: 'patients',
    factory: Vault.new,
    timestamps: false,
    guarded: [],
    fillable: ['visits', 'card', 'prefs', 'prefs->pin', 'patients.prefs->pin'],
    casts: {'card': Cast.encrypted, 'prefs': Cast.encryptedJson},
    observers: [const _CountsUpdates()],
  );

  @override
  ModelDefinition<Vault> get modelDefinition => definition;
}

/// A [Patient] whose casts change while the application runs.
final class Changing extends Model {
  static late ModelDefinition<Changing> definition;

  static void define(Map<String, Cast> casts) {
    definition = ModelDefinition<Changing>(
      table: 'patients',
      factory: Changing.new,
      timestamps: false,
      guarded: [],
      casts: casts,
    );
  }

  @override
  ModelDefinition<Changing> get modelDefinition => definition;
}

final class _CountsUpdates extends ModelObserver<Vault> {
  const _CountsUpdates();

  @override
  Future<bool?> updating(Vault model) async {
    Vault.updates++;
    return null;
  }
}

void main() {
  late Application app;
  late Directory base;

  Future<void> boot([Map<String, String> env = const {}]) async {
    base = Directory.systemTemp.createTempSync('encrypted_cast');
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': _key,
          'DB_DATABASE': ':memory:',
          ...env,
        })
        .withLogLevel(LogLevel.critical)
        .create();
    await app.boot();
    await app.run(() async {
      await Schema.create('patients', (t) {
        t.id();
        t.string('name').nullable();
        t.text('card').nullable();
        t.text('prefs').nullable();
        t.integer('visits').nullable();
      });
    });
  }

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  Future<Map<String, Object?>> row(Object? id) async =>
      (await DB.table('patients').where('id', id).first())!;

  test('what Laravel stored is read, in either cipher', () async {
    await boot();
    await app.run(() async {
      for (final card in [_card, _cardGcm]) {
        final id = await DB.table('patients').insertGetId({
          'card': card,
          'prefs': _prefs,
        });
        final patient = await Patient.query().findOrFail(id!);
        expect(patient['card'], '5105 1051 0510 5100 é');
        expect(patient['prefs'], {
          'city': 'Ubud',
          'tags': ['a/b', 1.5],
        });
        expect(patient.isDirty(), isFalse);
      }
    });
  });

  for (final cipher in ['AES-256-CBC', 'AES-256-GCM']) {
    test('$cipher: the column holds what Crypt reads, and no text', () async {
      await boot({'APP_CIPHER': cipher});
      await app.run(() async {
        final queries = <QueryExecuted>[];
        DB.listen(queries.add);
        final patient = await Patient.query().create({
          'name': 'Ana',
          'card': '4111',
          'prefs': {
            'tags': [1, 'é'],
          },
        });
        expect(patient['card'], '4111');
        final stored = await row(patient.key);
        expect(await Crypt.decryptString(stored['card']! as String), '4111');
        expect(
          jsonDecode(await Crypt.decryptString(stored['prefs']! as String)),
          {
            'tags': [1, 'é'],
          },
        );
        // The log of a query has what is stored.
        final bound = queries.expand((q) => q.bindings).toList();
        expect(bound, contains(stored['card']));
        expect(bound, isNot(contains('4111')));

        final read = await Patient.query().findOrFail(patient.key!);
        expect(read['card'], '4111');
        expect(read['prefs'], {
          'tags': [1, 'é'],
        });
      });
    });
  }

  test(
    'null stays null, an empty text is encrypted, a number is text',
    () async {
      await boot();
      await app.run(() async {
        final patient = await Patient.query().create({
          'card': null,
          'prefs': null,
        });
        expect(await row(patient.key), containsPair('card', null));
        expect(patient['card'], isNull);
        patient['card'] = '';
        expect(patient['card'], '');
        await patient.save();
        expect((await row(patient.key))['card'], hasLength(greaterThan(50)));
        patient['card'] = 42;
        expect(patient['card'], '42');
        expect(
          () => patient['card'] = ['a secret'],
          throwsA(
            isA<ArgumentError>().having(
              (e) => '$e',
              'text',
              isNot(contains('a secret')),
            ),
          ),
        );
      });
    },
  );

  group('a JSON path into an encrypted column', () {
    // What the row holds is one encrypted text, and no other text.
    Future<Object?> stored(Object? id, String column) async {
      final raw = (await row(id))[column]! as String;
      expect(raw, isNot(contains('TOPSECRET')));
      return jsonDecode(await Crypt.decryptString(raw));
    }

    test('is set in a null column, and in what the column holds', () async {
      await boot();
      await app.run(() async {
        final patient = await Patient.query().create({'name': 'A'});
        patient['prefs->pin'] = 'TOPSECRET';
        expect(patient['prefs'], {'pin': 'TOPSECRET'});
        expect(patient.attributes.keys, isNot(contains('prefs->pin')));
        expect(patient.isDirty('prefs'), isTrue);
        await patient.save();
        expect(await stored(patient.key, 'prefs'), {'pin': 'TOPSECRET'});

        final read = await Patient.query().findOrFail(patient.key!);
        read['prefs->a->b.c'] = 1;
        read['prefs->pin'] = 'TOPSECRET 2';
        await read.save();
        expect(await stored(read.key, 'prefs'), {
          'pin': 'TOPSECRET 2',
          'a': {
            'b': {'c': 1},
          },
        });
        expect((await read.fresh())!['prefs'], read['prefs']);
      });
    });

    test('each way that sets an attribute sets it so', () async {
      await boot();
      await app.run(() async {
        final ways =
            <String, Future<void> Function(Vault, Map<String, Object?>)>{
              'fill': (v, values) async => v.fill(values),
              'forceFill': (v, values) async => v.forceFill(values),
              'update': (v, values) => v.update(values),
              'increment': (v, values) => v.increment('visits', 1, values),
              'decrement': (v, values) => v.decrement('visits', 1, values),
              'setAttr': (v, values) async => values.forEach(v.setAttr),
            };
        for (final MapEntry(key: name, value: way) in ways.entries) {
          for (final path in ['prefs->pin', 'patients.prefs->pin']) {
            final vault = await Vault.definition.query().create({
              'prefs': {'city': 'Ubud'},
            });
            await way(vault, {path: 'TOPSECRET'});
            await vault.save();
            expect(await stored(vault.key, 'prefs'), {
              'city': 'Ubud',
              'pin': 'TOPSECRET',
            }, reason: '$name $path');
          }
        }
        final made = await Vault.definition.query().create({
          'prefs->pin': 'TOPSECRET',
        });
        expect(await stored(made.key, 'prefs'), {'pin': 'TOPSECRET'});
      });
    });

    test('lists are kept as PHP keeps an array', () async {
      await boot();
      await app.run(() async {
        final patient = Patient()
          ..forceFill({
            'prefs': {
              'tags': ['a', 'b'],
              'n': 5,
              'none': <Object?>[],
            },
          });
        patient['prefs->tags->1'] = 'c';
        patient['prefs->tags->2'] = 'd';
        patient['prefs->n->x'] = true;
        patient['prefs->none->x'] = 1;
        expect(patient['prefs'], {
          'tags': ['a', 'c', 'd'],
          'n': {'x': true},
          'none': {'x': 1},
        });
        patient['prefs->tags->9'] = 'z';
        expect((patient['prefs']! as Map)['tags'], {
          '0': 'a',
          '1': 'c',
          '2': 'd',
          '9': 'z',
        });
      });
    });

    test('a Cast.encrypted column takes one where its text is JSON', () async {
      await boot();
      await app.run(() async {
        final patient = await Patient.query().create({'name': 'A'});
        patient['card->pin'] = 'TOPSECRET';
        await patient.save();
        patient['card->n'] = 2;
        await patient.save();
        expect(await stored(patient.key, 'card'), {'pin': 'TOPSECRET', 'n': 2});
      });
    });

    test('over a value that is no map or list it is refused', () async {
      await boot();
      await app.run(() async {
        for (final (column, value) in [('card', 'TOPSECRET'), ('prefs', 7)]) {
          final patient = Patient()..setAttr(column, value);
          final before = Map.of(patient.attributes);
          expect(
            () => patient['$column->pin'] = 'x',
            throwsA(
              isA<ArgumentError>().having(
                (e) => '$e',
                'text',
                allOf(contains('$column->pin'), isNot(contains('TOPSECRET'))),
              ),
            ),
          );
          expect(patient.attributes, before);
        }
      });
    });

    test('of a column that was not read, or not decrypted, it writes '
        'nothing', () async {
      await boot();
      await app.run(() async {
        final made = await Patient.query().create({
          'name': 'A',
          'prefs': {'city': 'Ubud'},
        });
        final part = (await Patient.query().select([
          'id',
          'name',
        ]).firstOrFail());
        expect(
          () => part['prefs->pin'] = 'x',
          throwsA(isA<MissingAttributeException>()),
        );
        await DB.table('patients').where('id', made.key).update({'prefs': '?'});
        final broken = await Patient.query().findOrFail(made.key!);
        expect(
          () => broken['prefs->pin'] = 'x',
          throwsA(isA<DecryptException>()),
        );
        expect(broken.isDirty(), isFalse);
      });
    });
  });

  test('extra of a model that does not exist is encrypted too', () async {
    await boot();
    await app.run(() async {
      final made = await Vault.definition.query().create({'visits': 1});
      final byKey = Vault()..setAttr('id', made.key);
      await byKey.increment('visits', 2, {'card': 'TOPSECRET'});
      final held = await row(made.key);
      expect(held['visits'], 3);
      expect(await Crypt.decryptString(held['card']! as String), 'TOPSECRET');
      expect(byKey['card'], 'TOPSECRET');
      await expectLater(
        () => byKey.increment('visits', 1, {'prefs->pin': 'TOPSECRET'}),
        throwsArgumentError,
      );
      expect((await row(made.key))['visits'], 3);
    });
  });

  test('a cast that a definition loses is gone at once', () async {
    await boot();
    Changing.define({'card': Cast.encrypted});
    final patient = Changing()..setAttr('name', 'Siti');
    Changing.definition.casts.remove('card');
    for (final (i, key) in ['card', 'CARD', 'patients.card'].indexed) {
      patient.setAttr(key, '$i');
      expect(patient['card'], '$i', reason: key);
    }
  });

  test('a cast that a definition gets later counts at once', () async {
    await boot();
    Changing.define({});
    await app.run(() async {
      final made = await Changing.definition.query().create({'visits': 1});
      Changing.definition.casts['card'] = Cast.encrypted;
      final byKey = Changing()..setAttr('id', made.key);
      await byKey.increment('visits', 2, {'card': 'TOPSECRET'});
      final held = await row(made.key);
      expect(held['visits'], 3);
      expect(await Crypt.decryptString(held['card']! as String), 'TOPSECRET');
      await expectLater(
        () => Changing.definition.query().increment('card'),
        throwsArgumentError,
      );
    });
  });

  test('increment and decrement of an encrypted column are refused', () async {
    await boot();
    await app.run(() async {
      final vault = await Vault.definition.query().create({'card': 5});
      final before = await row(vault.key);
      Vault.updates = 0;
      final queries = <QueryExecuted>[];
      DB.listen(queries.add);
      final byKey = Vault()..setAttr('id', vault.key);
      for (final column in ['card', 'patients.card', 'card->n', ' card ']) {
        for (final (name, call) in <(String, Future<int> Function())>[
          ('increment()', () => vault.increment(column)),
          ('decrement()', () => vault.decrement(column)),
          ('increment()', () => byKey.increment(column)),
          ('decrement()', () => byKey.decrement(column)),
          ('increment()', () => Vault.definition.query().increment(column)),
          ('decrement()', () => Vault.definition.query().decrement(column)),
        ]) {
          await expectLater(
            call,
            throwsA(
              isA<ArgumentError>().having(
                (e) => '$e',
                'text',
                allOf(contains(name), contains('encrypted column [card]')),
              ),
            ),
            reason: '$name $column',
          );
        }
      }
      await expectLater(
        () => Vault.definition.query().aliasTable('v').increment('v.card'),
        throwsArgumentError,
      );
      expect(Vault.updates, 0);
      expect(queries, isEmpty);
      expect(await row(vault.key), before);
      expect(vault['card'], '5');
    });
  });

  test('a query refuses a JSON path into an encrypted column, which it would '
      'write as plain text', () async {
    await boot();
    await app.run(() async {
      final empty = await Vault.definition.query().create({'visits': 1});
      final full = await Vault.definition.query().create({
        'visits': 1,
        'prefs': {'a': 1},
      });
      final before = [await row(empty.key), await row(full.key)];
      final queries = <QueryExecuted>[];
      DB.listen(queries.add);
      for (final column in ['prefs->pin', 'patients.prefs->pin', ' prefs->x']) {
        final values = {'name': 'n', column: '4711'};
        for (final (name, call) in <(String, Future<int> Function())>[
          ('update()', () => Vault.definition.query().update(values)),
          (
            'increment()',
            () => Vault.definition.query().increment('visits', 1, values),
          ),
          (
            'decrement()',
            () => Vault.definition.query().decrement('visits', 1, values),
          ),
        ]) {
          await expectLater(
            call,
            throwsA(
              isA<ArgumentError>().having(
                (e) => '$e',
                'text',
                allOf(
                  contains(name),
                  contains('encrypted column [prefs]'),
                  isNot(contains('4711')),
                ),
              ),
            ),
            reason: '$name $column',
          );
        }
      }
      for (final query in [
        Vault.definition.query().aliasTable('v'),
        Vault.definition.query()..builder.from('patients', alias: 'v'),
        Vault.definition.query()..builder.from('patients as v'),
      ]) {
        for (final column in ['v.prefs->pin', ' V . prefs->pin', 'prefs->x']) {
          await expectLater(
            () => query.update({column: '4711'}),
            throwsArgumentError,
            reason: column,
          );
        }
      }
      expect(queries, isEmpty);
      expect([await row(empty.key), await row(full.key)], before);
    });
  });

  test('a value that is not to be decrypted fails when it is read', () async {
    await boot();
    await app.run(() async {
      final id = await DB.table('patients').insertGetId({
        'name': 'Bo',
        'card': 'a plain text',
      });
      final patient = await Patient.query().findOrFail(id!);
      expect(patient['name'], 'Bo');
      expect(() => patient['card'], throwsA(isA<DecryptException>()));
      expect(patient.toJson, throwsA(isA<DecryptException>()));
      // It can be replaced.
      patient['card'] = 'new';
      expect(patient.isDirty('card'), isTrue);
      await patient.save();
      expect((await Patient.query().findOrFail(id))['card'], 'new');
    });
  });

  test('dirty is a change of the text, not of its encryption', () async {
    await boot();
    await app.run(() async {
      final patient = await Patient.query().create({
        'card': '1',
        'prefs': {'a': 1},
      });
      final before = await row(patient.key);
      patient.fill({
        'card': '1',
        'prefs': {'a': 1},
      });
      expect(patient.getDirty(), isEmpty);
      await patient.save();
      expect(await row(patient.key), before);
      patient['prefs'] = {'a': 1.0};
      expect(patient.getDirty().keys, ['prefs']);
      patient['card'] = '2';
      expect(patient.isDirty('card'), isTrue);
      patient['card'] = null;
      expect(patient.isDirty('card'), isTrue);
    });
  });

  test('with APP_PREVIOUS_KEYS a value set again is written again', () async {
    await boot({'APP_PREVIOUS_KEYS': _oldKey});
    await app.run(() async {
      final id = await DB.table('patients').insertGetId({'card': _kept});
      final patient = await Patient.query().findOrFail(id!);
      expect(patient['card'], 'kept');
      expect(patient.isDirty(), isFalse);
      patient['card'] = 'kept';
      expect(patient.isDirty('card'), isTrue);
      await patient.save();
      final stored = (await row(id))['card']! as String;
      expect(await Encrypter.fromAppKey(_key).decryptString(stored), 'kept');
    });
  });

  test('toJson, replicate, and what goes past the casts', () async {
    await boot();
    await app.run(() async {
      final patient = await Patient.query().create({
        'card': '4111',
        'prefs': {'a': 1},
      });
      final read = await Patient.query().findOrFail(patient.key!);
      expect(read.toJson(), containsPair('card', '4111'));
      expect(read.toJson(), containsPair('prefs', {'a': 1}));
      expect(jsonDecode(utf8.decode(await Response.json([read]).bodyBytes())), [
        read.toJson(),
      ]);

      final copy = read.replicate();
      expect(copy['card'], '4111');
      await copy.save();
      expect((await Patient.query().findOrFail(copy.key!))['card'], '4111');

      // Two encryptions of one text differ: no `where` finds it.
      expect(await Patient.query().where('card', '4111').count(), 0);
      // The query's own columns are as they are stored.
      final plucked = await Patient.query()
          .where('id', patient.key)
          .pluck('card');
      expect(plucked, [(await row(patient.key))['card']]);
    });
  });

  test(
    'a StringEncrypter of the application takes the place of its own',
    () async {
      await boot();
      final own = Encrypter.fromAppKey(_oldKey);
      app.container.instance<StringEncrypter>(own);
      await app.run(() async {
        final patient = await Patient.query().create({'card': '4111'});
        final stored = (await row(patient.key))['card']! as String;
        expect(own.decryptStringSync(stored), '4111');
        expect(Crypt.decryptString(stored), throwsA(isA<DecryptException>()));
      });
    },
  );

  test('model:show names them as Laravel does', () async {
    await boot();
    expect(castName(Cast.encrypted), 'encrypted');
    expect(castName(Cast.encryptedJson), 'encrypted:json');
  });

  test('without an APP_KEY the attribute says so, not the row', () async {
    await boot({'APP_KEY': ''});
    await app.run(() async {
      final id = await DB.table('patients').insertGetId({'card': _card});
      final patient = await Patient.query().findOrFail(id!);
      expect(() => patient['card'], throwsA(isA<ConfigException>()));
    });
  });
}
