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
/// Laravel 13.44.1 on PHP 8.4.28 (Laravel 12.74.0 gives the same rows). The
/// test reads the file and needs no PHP.
const String _measured =
    'test/validation/fixtures/laravel_attribute_names.json';

/// Where Daravel names a field differently from Laravel: the reason, the
/// rows (as [_Row.input]) and what Daravel answers for each, as JSON. A row
/// here must differ from Laravel and give exactly this answer, so neither
/// side moves unseen. The validation guide lists the reasons a reader
/// meets.
const Map<String, Map<String, String>> _knownDifferences = {
  // Laravel: str_replace('_', ' ', Str::snake($attribute)), so an upper
  // case letter starts a word. Daravel replaces the underscores only.
  'a name with an upper case letter is not split into words': {
    '[{},{"firstName":"required"},{},{},"en"]':
        '{"firstName":["The firstName field is required."]}',
    '[{},{"Title":"required"},{},{},"en"]':
        '{"Title":["The Title field is required."]}',
    '[{},{"HTTPCode":"required"},{},{},"en"]':
        '{"HTTPCode":["The HTTPCode field is required."]}',
    '[{},{"user_ID":"required"},{},{},"en"]':
        '{"user_ID":["The user ID field is required."]}',
    '[{},{"firstName":"required"},{},{"en":{"first_name":"given name"}},"en"]':
        '{"firstName":["The firstName field is required."]}',
    '[{"user":{"id":1}},{"user.firstName":"required"},{},{},"en"]':
        '{"user.firstName":["The user.firstName field is required."]}',
    '[{"items":[{"id":1}]},{"items.0.firstName":"required"},{},{},"en"]':
        '{"items.0.firstName":["The items.0.firstName field is required."]}',
    '[{"firstField":"x","otherField":"y"},{"firstField":"same:otherField"},{},{},"en"]':
        '{"firstField":["The firstField field must match otherField."]}',
    '[{"firstField":"x","otherField":"y"},{"firstField":"same:otherField"},{},{"en":{"otherField":"other line"}},"en"]':
        '{"firstField":["The firstField field must match other line."]}',
  },
  // Laravel shows a field that a wildcard rule names ($implicitAttributes)
  // as it is written, underscores included. Daravel replaces them there
  // too.
  'a field of a wildcard rule has its underscores replaced': {
    '[{"items":[{"id":1}]},{"items.*.first_name":"required"},{},{},"en"]':
        '{"items.0.first_name":["The items.0.first name field is required."]}',
    '[{"items":[{"a":"x","other_b":"y"}]},{"items.*.a":"same:items.*.other_b","items.*.other_b":"string"},{},{},"en"]':
        '{"items.0.a":["The items.0.a field must match items.0.other b."]}',
    '[{"items":[{"a":"z"}],"allowed_list":["x"]},{"items.*.a":"in_array:allowed_list.*","allowed_list.*":"string"},{},{},"en"]':
        '{"items.0.a":["The items.0.a field must exist in allowed list.*."]}',
  },
  // Laravel's getAttributeFromLocalArray matches every key that holds `*`
  // against the field, in the order of the array. Daravel reads the
  // field's own key and its rule key (or the parameter as written).
  'a key with a wildcard counts only when it is the rule key': {
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.*.*":"any item field"},{},"en"]':
        '{"items.0.name":["The items.0.name field is required."]}',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"*.*.name":"any name"},{},"en"]':
        '{"items.0.name":["The items.0.name field is required."]}',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{},{"en":{"items.*.*":"any item field"}},"en"]':
        '{"items.0.name":["The items.0.name field is required."]}',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.*.*":"any item field","items.*.name":"item name"},{},"en"]':
        '{"items.0.name":["The item name field is required."]}',
    '[{"items":[{"id":1}]},{"items.0.name":"required"},{"items.*.name":"item name"},{},"en"]':
        '{"items.0.name":["The items.0.name field is required."]}',
    '[{"items":[{"id":1}]},{"items.0.name":"required"},{},{"en":{"items.*.name":"item name"}},"en"]':
        '{"items.0.name":["The items.0.name field is required."]}',
    '[{"first_field":"x","items":[{"b":"y"}]},{"first_field":"same:items.0.b"},{"items.*.b":"item b"},{},"en"]':
        '{"first_field":["The first field field must match items.0.b."]}',
  },
  // Translator.addLines keeps a line that is not a string as its Dart
  // text, and the validator cannot tell it from a line that says the same.
  // Laravel keeps the value: Arr::dot makes a key of each index of a list,
  // and a boolean or a number is read as PHP reads it (true is `1`; false
  // and 0.0 are no name).
  'a line that is not a string is its text': {
    '[{},{"title":"required"},{},{"en":{"title":["a","b"]}},"en"]':
        '{"title":["The [a, b] field is required."]}',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items":[{"name":"first item name"}]}},"en"]': '{"items.0.name":["The items.0.name field is required."],"items.1.name":["The items.1.name field is required."]}',
    '[{},{"title":"required"},{},{"en":{"title":false}},"en"]':
        '{"title":["The false field is required."]}',
    '[{},{"title":"required"},{},{"en":{"title":true}},"en"]':
        '{"title":["The true field is required."]}',
    '[{},{"title":"required"},{},{"en":{"title":0.0}},"en"]':
        '{"title":["The 0.0 field is required."]}',
  },
  // Laravel takes the whole `attributes` array from the first locale that
  // has one with an entry (Translator::getLine); Daravel's translator
  // falls back line by line.
  'a line missing in the locale is taken from the fallback locale': {
    '[{},{"title":"required"},{},{"fr":{"name":"nom"},"en":{"title":"heading"}},"fr"]':
        '{"title":["The heading field is required."]}',
    '[{},{"title":"required"},{},{"fr":{"title":{"a":"b"}},"en":{"title":"heading"}},"fr"]':
        '{"title":["The heading field is required."]}',
  },
};

/// The name a validation message shows for a field against Laravel itself:
/// each row is a validator with custom attributes and `validation.attributes`
/// translation lines, and the errors `Validator::make` gives for it, in
/// `:attribute` and in the `:other`, `:values` and `:date` of the rules that
/// name another field.
void main() {
  final golden =
      jsonDecode(File(_measured).readAsStringSync()) as Map<String, Object?>;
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
  // Each known row: its reason and Daravel's answer.
  final known = {
    for (final MapEntry(key: reason, value: answers)
        in _knownDifferences.entries)
      for (final MapEntry(key: input, value: answer) in answers.entries)
        input: (reason: reason, answer: answer),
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

  test('the golden is from Laravel 13 and holds the grid', () {
    expect(golden['laravel'], startsWith('13.'));
    expect(rows, hasLength(156));
    expect({for (final row in rows) row.input}, hasLength(rows.length));
    expect(rows.where((row) => row.errors.isEmpty), isEmpty);
    expect(rows.map((row) => row.input), containsAll(known.keys));
    expect(known, hasLength(26));
    expect(
      _knownDifferences.values.fold<int>(0, (n, rows) => n + rows.length),
      known.length,
      reason: 'a row is listed under two reasons',
    );
  });

  test('every field is named as in Laravel', () async {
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
    expect(compared, 130);
    expect(different, isEmpty, reason: different.join('\n'));
  });

  // A row leaves the list when Daravel answers as Laravel, and its answer
  // is corrected there when Daravel's changes: the test says which.
  test('a known difference differs from Laravel and is what it was', () async {
    final wrong = <String>[];
    for (final row in rows) {
      final listed = known[row.input];
      if (listed == null) {
        continue;
      }
      final actual = jsonEncode(await run(row));
      if (actual == jsonEncode(row.errors)) {
        wrong.add('${row.input} (${listed.reason})\n  now as Laravel: $actual');
      } else if (actual != listed.answer) {
        wrong.add(
          '${row.input} (${listed.reason})\n'
          '  listed:  ${listed.answer}\n'
          '  Daravel: $actual\n'
          '  Laravel: ${jsonEncode(row.errors)}',
        );
      }
    }
    expect(wrong, isEmpty, reason: wrong.join('\n'));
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

    const rules = <String, Object>{
      'first_name': 'required',
      'items.*.unit_price': 'required',
      'second_name': 'same:first_name',
    };
    const data = <String, Object?>{
      'second_name': 'x',
      'items': [
        {'id': 1},
      ],
    };
    const unnamed = {
      'first_name': ['The first name field is required.'],
      'items.0.unit_price': ['The items.0.unit price field is required.'],
      'second_name': ['The second name field must match first name.'],
    };

    test('outside any container a field is named by itself', () async {
      final root = Container.rootOrNull;
      Container.setRoot(null);
      addTearDown(() => Container.setRoot(root));
      expect(Container.currentOrNull, isNull);
      expect(await Validator(data, rules).run(), unnamed);
      // A custom name needs no container either.
      expect(
        await Validator(
          data,
          rules,
          attributes: const {'first_name': 'given name'},
        ).run(),
        {
          ...unnamed,
          'first_name': ['The given name field is required.'],
          'second_name': ['The second name field must match given name.'],
        },
      );
    });

    test('in a container without a translator too', () async {
      final container = Container();
      expect(container.tryMake<TranslationLines>(), isNull);
      expect(
        await container.runScoped(
          'request',
          (_) => Validator(data, rules).run(),
        ),
        unnamed,
      );
    });

    // getDisplayableAttribute asks for the rule key only after the custom
    // attributes and the lines of the field itself gave nothing it takes.
    // The last two rows of the golden measure that round; this test holds
    // the same order with the two kinds of entry side by side.
    test(
      'an empty name for the item leaves the names of its rule key',
      () async {
        Future<Map<String, List<String>>> named(
          Map<String, String> custom,
          Map<String, Object?> lines,
        ) {
          final translator = Translator()
            ..addLines({
              'validation': {'attributes': lines},
            }, 'en');
          final container = Container()..instance<TranslationLines>(translator);
          return container.runScoped(
            'request',
            (_) => Validator(
              const {
                'items': [
                  {'id': 1},
                ],
              },
              const {'items.*.name': 'required'},
              attributes: custom,
            ).run(),
          );
        }

        expect(
          await named(const {
            'items.0.name': '',
            'items.*.name': 'custom item name',
          }, const {}),
          {
            'items.0.name': ['The custom item name field is required.'],
          },
        );
        expect(
          await named(const {}, const {
            'items.0.name': '',
            'items.*.name': 'item line',
          }),
          {
            'items.0.name': ['The item line field is required.'],
          },
        );
        // The custom name of the rule key before the line of the rule key.
        expect(
          await named(
            const {'items.0.name': '', 'items.*.name': 'custom item name'},
            const {'items.0.name': '0', 'items.*.name': 'item line'},
          ),
          {
            'items.0.name': ['The custom item name field is required.'],
          },
        );
      },
    );

    // Daravel only: Laravel reads the `attributes` array of the keyed lines
    // and never a JSON line, while `TranslationLines.line` answers with
    // either kind and cannot say which.
    test('a JSON line under the same key names the field', () async {
      final translator = Translator()
        ..addJson({'validation.attributes.title': 'json title'}, 'en');
      final container = Container()..instance<TranslationLines>(translator);
      expect(
        await container.runScoped(
          'request',
          (_) => Validator(const {}, const {'title': 'required'}).run(),
        ),
        {
          'title': ['The json title field is required.'],
        },
      );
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
