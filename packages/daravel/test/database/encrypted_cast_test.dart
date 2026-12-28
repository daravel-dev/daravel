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
