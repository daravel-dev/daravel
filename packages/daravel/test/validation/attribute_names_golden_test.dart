import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// One row of `fixtures/laravel_attribute_names.json`: [input] is the row
/// without its errors, as the generator writes it.
typedef _Row = ({
  String input,
  Map<String, Object?> data,
  Map<String, Object> rules,
  Map<String, String> custom,
  Map<String, Map<String, Object?>> translations,
  String locale,
  Map<String, List<String>> errors,
});

/// The output of `tool/validation/laravel_attribute_names.php`, run in
/// Laravel.
const String _measured =
    'test/validation/fixtures/laravel_attribute_names.json';

/// The same rows with the errors Laravel 13.44.1 is expected to give, from
/// reading `getDisplayableAttribute` and what it calls at the tag v13.44.1:
/// read only while [_measured] does not exist, and deleted once it does.
const String _expected =
    'test/validation/fixtures/'
    'laravel_attribute_names.expected-from-source.json';

/// Where Daravel names a field differently from Laravel, by the reason and
/// the rows (as [_Row.input]). The golden found them; none was changed with
/// the translation lines, and the validation guide lists those a reader
/// meets.
const Map<String, List<String>> _knownDifferences = {
  // Laravel: str_replace('_', ' ', Str::snake($attribute)), so an upper
  // case letter starts a word. Daravel replaces the underscores only.
  'a name with an upper case letter is not split into words': [
    '[{},{"firstName":"required"},{},{},"en"]',
    '[{},{"Title":"required"},{},{},"en"]',
    '[{},{"HTTPCode":"required"},{},{},"en"]',
    '[{},{"user_ID":"required"},{},{},"en"]',
    '[{},{"firstName":"required"},{},{"en":{"first_name":"given name"}},"en"]',
    '[{"user":{"id":1}},{"user.firstName":"required"},{},{},"en"]',
    '[{"items":[{"id":1}]},{"items.0.firstName":"required"},{},{},"en"]',
    '[{"firstField":"x","otherField":"y"},{"firstField":"same:otherField"},{},{},"en"]',
    '[{"firstField":"x","otherField":"y"},{"firstField":"same:otherField"},{},{"en":{"otherField":"other line"}},"en"]',
  ],
  // Laravel shows a field of a wildcard rule ($implicitAttributes) as it
  // is written, underscores included. Daravel replaces them there too.
  'a field of a wildcard rule has its underscores replaced': [
    '[{"items":[{"id":1}]},{"items.*.first_name":"required"},{},{},"en"]',
    '[{"items":[{"a":"x","other_b":"y"}]},{"items.*.a":"same:items.*.other_b","items.*.other_b":"string"},{},{},"en"]',
  ],
  // Laravel's getAttributeFromLocalArray matches every key that holds `*`
  // against the field, in the order of the array. Daravel reads the
  // field's own key and its rule key (or the parameter as written).
  'a key with a wildcard counts only when it is the rule key': [
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.*.*":"any item field"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"*.*.name":"any name"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{},{"en":{"items.*.*":"any item field"}},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.*.*":"any item field","items.*.name":"item name"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.0.name":"required"},{"items.*.name":"item name"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.0.name":"required"},{},{"en":{"items.*.name":"item name"}},"en"]',
  ],
  // Translator.addLines keeps a list as its text; Laravel's Arr::dot
  // makes a key of each index.
  'a list among the translation lines is one line': [
    '[{},{"title":"required"},{},{"en":{"title":["a","b"]}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items":[{"name":"first item name"}]}},"en"]',
  ],
  // Laravel takes the whole `attributes` array from the first locale that
  // has one with an entry (Translator::getLine); Daravel's translator
  // falls back line by line.
  'a line missing in the locale is taken from the fallback locale': [
    '[{},{"title":"required"},{},{"fr":{"name":"nom"},"en":{"title":"heading"}},"fr"]',
    '[{},{"title":"required"},{},{"fr":{"title":{"a":"b"}},"en":{"title":"heading"}},"fr"]',
  ],
};

/// The name a validation message shows for a field against Laravel itself:
/// each row is a validator with custom attributes and `validation.attributes`
/// translation lines, and the errors `Validator::make` gives for it, in
/// `:attribute` and in the `:other`, `:values` and `:date` of the rules that
/// name another field. The test reads the file and needs no PHP.
void main() {
  final measured = File(_measured).existsSync();
  final golden = jsonDecode(
    File(measured ? _measured : _expected).readAsStringSync(),
  ) as Map<String, Object?>;
  // Until the generator has run in Laravel, the rows are what its source
  // says, and every test here says so in its name.
  final origin = measured ? 'Laravel' : 'Laravel as expected from its source';
  final rows = <_Row>[
    for (final row in (golden['rows']! as List<Object?>).cast<List<Object?>>())
      (
        input: jsonEncode(row.sublist(0, 5)),
        data: row[0]! as Map<String, Object?>,
        rules: (row[1]! as Map<String, Object?>).cast<String, Object>(),
        custom: (row[2]! as Map<String, Object?>).cast<String, String>(),
        translations: (row[3]! as Map<String, Object?>)
            .cast<String, Map<String, Object?>>(),
        locale: row[4]! as String,
        errors: {
          for (final MapEntry(:key, :value)
              in (row[5]! as Map<String, Object?>).entries)
            key: (value! as List<Object?>).cast<String>(),
        },
      ),
  ];
  final known = {
    for (final MapEntry(key: reason, value: inputs)
        in _knownDifferences.entries)
      for (final input in inputs) input: reason,
  };

  // The row's translator: its lines under `validation.attributes` of each
  // locale, falling back to `en` as the generator's does.
  Future<Map<String, List<String>>> run(_Row row) {
    final translator = Translator();
    for (final MapEntry(key: locale, value: attributes)
        in row.translations.entries) {
      translator.addLines({
        'validation': {'attributes': attributes},
      }, locale);
    }
    final container = Container()..instance<TranslationLines>(translator);
    return container.runScoped(
      'request',
      (_) => Validator(
        row.data,
        row.rules,
        attributes: row.custom,
        locale: row.locale,
      ).run(),
    );
  }

  test('the golden holds the grid ($origin)', () {
    if (measured) {
      expect(golden['laravel'], startsWith('13.'));
    } else {
      expect(golden['laravel'], isNull);
      expect(golden['provisional'], startsWith('Not measured.'));
    }
    expect(rows, hasLength(125));
    expect({for (final row in rows) row.input}, hasLength(rows.length));
    expect(rows.where((row) => row.errors.isEmpty), isEmpty);
    expect(rows.map((row) => row.input), containsAll(known.keys));
    expect(known, hasLength(21));
  });

  test('every field is named as in $origin', () async {
    final different = <String>[];
    var compared = 0;
    for (final row in rows) {
      if (known.containsKey(row.input)) {
        continue;
      }
      compared++;
      final actual = await run(row);
      if (jsonEncode(actual) != jsonEncode(row.errors)) {
        different.add(
          '${row.input}\n'
          '  Laravel: ${jsonEncode(row.errors)}\n'
          '  Daravel: ${jsonEncode(actual)}',
        );
      }
    }
    expect(compared, 104);
    expect(different, isEmpty, reason: different.join('\n'));
  });

  // A row leaves this list when Daravel answers as Laravel: the test says
  // which.
  test('the known differences from $origin are still differences', () async {
    final same = <String>[];
    for (final row in rows) {
      final reason = known[row.input];
      if (reason == null) {
        continue;
      }
      final actual = await run(row);
      if (jsonEncode(actual) == jsonEncode(row.errors)) {
        same.add('${row.input} ($reason)');
      }
    }
    expect(same, isEmpty, reason: same.join('\n'));
  });

  group('not in the golden', () {
    Application app() => Application.configure()
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withTranslations({
          'id': {
            'validation': {
              'attributes': {
                'name': 'nama',
                'email': 'surel',
                'items.*.price': 'harga',
              },
            },
          },
          'en': {
            'validation': {
              'attributes': {'name': 'full name', 'email': 'email address'},
            },
          },
        })
        .withRouting(
          api: (router) {
            router.post('/people', (_) => null).rules(const {
              'name': 'required',
              'email': 'required',
              'items.*.price': 'required',
            });
          },
        )
        .withMiddleware((middleware) {
          middleware.use(const [
            SetLocaleMiddleware(supported: ['en', 'id']),
          ]);
        })
        .create();

    test('a request is answered with the names of its locale (#489)', () async {
      final application = app();
      await application.boot();
      addTearDown(application.shutdown);
      final client = TestClient(application);
      const body = {
        'items': [
          {'id': 1},
        ],
      };
      final indonesian = await client.post('/api/people?lang=id', json: body);
      final english = await client.post('/api/people?lang=en', json: body);
      expect((jsonDecode(indonesian.body) as Map<String, Object?>)['errors'], {
        'name': ['Kolom nama wajib diisi.'],
        'email': ['Kolom surel wajib diisi.'],
        'items.0.price': ['Kolom harga wajib diisi.'],
      });
      expect((jsonDecode(english.body) as Map<String, Object?>)['errors'], {
        'name': ['The full name field is required.'],
        'email': ['The email address field is required.'],
        'items.0.price': ['The items.0.price field is required.'],
      });
    });

    test('a line is looked up once for each field of a run', () async {
      final lines = _CountingLines({
        'validation.attributes.items.*.code': 'code',
        'validation.attributes.items.7.code': 'the eighth code',
      });
      final container = Container()..instance<TranslationLines>(lines);
      final errors = await container.runScoped(
        'request',
        (_) => Validator(
          {
            'items': [
              for (var i = 0; i < 50; i++) {'code': i, 'kind': -1 - i},
            ],
          },
          const {
            'items.*.code': 'string|email|uuid',
            'items.*.kind': 'string|same:items.*.code',
          },
          locale: 'fr',
        ).run(),
      );
      // Three failing rules on each code, two on each kind.
      expect(errors, hasLength(100));
      expect(errors['items.7.code'], hasLength(3));
      expect(errors['items.7.code']!.first, contains('The the eighth code'));
      expect(errors['items.8.code']!.first, startsWith('The code field'));
      final asked = lines.asked.keys.where(
        (key) => key.startsWith('validation.attributes.'),
      );
      // Each code and each kind once, and each of the two rule keys once:
      // `same` names the code a second time and asks nothing new.
      expect(asked, hasLength(102));
      expect(
        lines.asked.entries.where(
          (entry) =>
              entry.key.startsWith('validation.attributes.') &&
              entry.value != 1,
        ),
        isEmpty,
      );
      expect(lines.locales, {'fr'});
    });
  });
}

/// Translation lines that count how often each key is asked for.
final class _CountingLines implements TranslationLines {
  _CountingLines(this._lines);

  final Map<String, String> _lines;

  /// The keys asked for, with the number of times.
  final Map<String, int> asked = {};

  /// The locales the attribute lines were asked in.
  final Set<String?> locales = {};

  @override
  String? line(String key, {String? locale, bool fallback = true}) {
    asked[key] = (asked[key] ?? 0) + 1;
    if (key.startsWith('validation.attributes.')) {
      locales.add(locale);
    }
    return _lines[key];
  }
}
