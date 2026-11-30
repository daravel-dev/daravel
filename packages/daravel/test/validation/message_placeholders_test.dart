import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The placeholders of a validation message are replaced in the text of
/// the template only: `:attribute` first, then each parameter in the order
/// of its map. A value that was put in is not read again, so an attribute
/// name, a custom attribute name or a parameter that holds text such as
/// `:other` is shown as it is.
///
/// Before, each replacement ran over the whole message so far, the values
/// already put in included. The tests below keep that replacement
/// ([sequential]) to compare with: the two give the same text wherever the
/// old one found its placeholders in the template alone
/// ([readsInsertedText] is false).
void main() {
  /// The message for [template] as the library fills it in.
  String fill(
    String template,
    String attribute, [
    Map<String, Object?> parameters = const {},
  ]) => ValidationMessages.resolve(
    'probe',
    locale: 'en',
    attribute: attribute,
    parameters: parameters,
    overrides: {'probe': template},
    laravelCompat: 12,
  );

  /// The replacement as it was: every step over the message so far.
  String sequential(
    String template,
    String attribute, [
    Map<String, Object?> parameters = const {},
  ]) {
    var message = template.replaceAll(':attribute', attribute);
    for (final entry in parameters.entries) {
      message = message.replaceAll(':${entry.key}', '${entry.value}');
    }
    return message;
  }

  /// Each placeholder of [template] replaced once, the values as they are:
  /// one walk over the template, at each place the first name (`:attribute`,
  /// then the parameters in order) that starts there. Written apart from
  /// the library, for parameter names without a colon.
  String once(
    String template,
    String attribute, [
    Map<String, Object?> parameters = const {},
  ]) {
    final names = [':attribute', for (final key in parameters.keys) ':$key'];
    final values = [attribute, for (final value in parameters.values) '$value'];
    final out = StringBuffer();
    var at = 0;
    while (at < template.length) {
      final found = names.indexWhere((name) => template.startsWith(name, at));
      if (found < 0) {
        out.write(template[at]);
        at++;
      } else {
        out.write(values[found]);
        at += names[found].length;
      }
    }
    return out.toString();
  }

  /// Whether [sequential] replaces a placeholder that is not wholly inside
  /// one stretch of the template's own text: one inside a value put in
  /// earlier, or one that a value completes together with the text before
  /// or after it (also where an empty value joined two stretches).
  bool readsInsertedText(
    String template,
    String attribute, [
    Map<String, Object?> parameters = const {},
  ]) {
    // The message so far in pieces, with whether each is template text.
    // Two stretches of template text always have a value between them.
    var pieces = <(String, bool)>[(template, true)];
    final steps = [
      (':attribute', attribute),
      for (final entry in parameters.entries)
        (':${entry.key}', '${entry.value}'),
    ];
    for (final (placeholder, value) in steps) {
      final text = pieces.map((piece) => piece.$1).join();
      final next = <(String, bool)>[];
      var match = text.indexOf(placeholder);
      var start = 0;
      for (final (piece, own) in pieces) {
        final end = start + piece.length;
        var from = start;
        while (match >= 0 && match < end) {
          if (!own || match + placeholder.length > end) {
            return true;
          }
          next
            ..add((text.substring(from, match), true))
            ..add((value, false));
          from = match + placeholder.length;
          match = text.indexOf(placeholder, from);
        }
        next.add((text.substring(from, end), own));
        start = end;
      }
      pieces = next;
    }
    return false;
  }

  int count(String text, String part) => part.allMatches(text).length;

  group('by hand', () {
    // Template, attribute, parameters, the message.
    final same = <(String, String, Map<String, Object?>, String)>[
      ('The :attribute field.', 'name', {}, 'The name field.'),
      (':attribute:attribute', 'ab', {}, 'abab'),
      ('::attribute', 'name', {}, ':name'),
      (':attribute:', 'name', {}, 'name:'),
      (':attributes', 'name', {}, 'names'),
      (':Attribute :ATTRIBUTE', 'name', {}, ':Attribute :ATTRIBUTE'),
      // Unknown placeholders and a lone colon stay.
      (':nope: a :b :', 'name', {'c': 1}, ':nope: a :b :'),
      ('of type: :values.', 'f', {'values': 'a, b'}, 'of type: a, b.'),
      // Where two names start at the same place the earlier one wins.
      (':value:values', 'f', {'value': 'V', 'values': 'W'}, 'VVs'),
      (':value:values', 'f', {'values': 'W', 'value': 'V'}, 'VW'),
      (':values', 'f', {'value': 'V'}, 'Vs'),
      (':value:values', 'f', {'values': 'W'}, ':valueW'),
      // `:attribute` is replaced before any parameter.
      (':attribute', 'name', {'attr': 'X', 'attribute': 'Y'}, 'name'),
      (':attribute :attr', 'name', {'attr': 'X'}, 'name X'),
      // An empty name is the colon itself: every colon left by then.
      (':a :b: :c', 'f', {'a': 'A', '': '#', 'c': 'C'}, 'A #b# #c'),
      (':attribute::', 'f', {'': '#'}, 'f##'),
      // Names are text, not patterns.
      (':a.b :axb', 'f', {'a.b': 'D'}, 'D :axb'),
      (
        r':x* :xx :$1 :(v) :[w] :\d',
        'f',
        {'x*': 'S', r'$1': 'G', '(v)': 'P', '[w]': 'B', r'\d': 'E'},
        'S :xx G P B E',
      ),
      // A value is written as `'$value'`.
      (
        ':a :b :c :d :e :f',
        'f',
        {
          'a': null,
          'b': 5,
          'c': 2.5,
          'd': true,
          'e': ['x', 'y'],
          'f': '',
        },
        'null 5 2.5 true [x, y] ',
      ),
      // A parameter name with a colon: the earlier name is replaced
      // wherever it stands, the later one in what is left.
      (':a:b', 'f', {'b': 'X', 'a:b': 'Y'}, ':aX'),
      (':a:b', 'f', {'a:b': 'Y', 'b': 'X'}, 'Y'),
      // A value that holds a placeholder of an earlier step stayed as it
      // was before, too.
      (
        ':attribute: :values',
        'f',
        {'values': ':attribute, x'},
        'f: :attribute, x',
      ),
      (':b :a', 'f', {'a': ':a', 'b': ':b :a'}, ':b :a :a'),
    ];
    for (final (template, attribute, parameters, message) in same) {
      test('"$template" with $parameters as before', () {
        expect(readsInsertedText(template, attribute, parameters), isFalse);
        expect(sequential(template, attribute, parameters), message);
        expect(fill(template, attribute, parameters), message);
      });
    }

    // Template, attribute, parameters, the message, the message before.
    final changed = <(String, String, Map<String, Object?>, String, String)>[
      // A value that holds a placeholder of a later step.
      (
        'The :attribute and :other.',
        'a :other b',
        {'other': 'O'},
        'The a :other b and O.',
        'The a O b and O.',
      ),
      (
        ':attribute :other :values',
        'f',
        {'other': ':values', 'values': 'a, b'},
        'f :values a, b',
        'f a, b a, b',
      ),
      (
        ':attribute :attribute',
        ':x:x',
        {'x': ':attribute'},
        ':x:x :x:x',
        ':attribute:attribute :attribute:attribute',
      ),
      (':attribute', '::', {'': '#'}, '::', '##'),
      // The same for a value that is not a string.
      (
        ':a :b',
        'f',
        {
          'a': [':b'],
          'b': 'X',
        },
        '[:b] X',
        '[X] X',
      ),
      // A value that completes a placeholder with the text before it: the
      // attribute, then a parameter, neither with a colon.
      (':val:attribute', 'ue', {'value': 'V'}, ':value', 'V'),
      ('::attribute', 'other', {'other': 'O'}, ':other', 'O'),
      (':oth:min', 'f', {'min': 'er', 'other': 'O'}, ':other', 'O'),
      // A value that starts a placeholder with the text after it.
      (':attributeother', 'x:', {'other': 'O'}, 'x:other', 'xO'),
      // An empty value between two stretches that form one: a parameter,
      // then the attribute.
      (':val:minue', 'f', {'min': '', 'value': 'V'}, ':value', 'V'),
      (':val:attributeue', '', {'value': 'V'}, ':value', 'V'),
      // Two values that form one next to each other.
      ('::attribute:min', 'oth', {'min': 'er', 'other': 'O'}, ':other', 'O'),
      (':attribute:min', ':oth', {'min': 'er', 'other': 'O'}, ':other', 'O'),
    ];
    for (final (template, attribute, parameters, message, before) in changed) {
      test('"$template" with "$attribute" and $parameters as written', () {
        expect(readsInsertedText(template, attribute, parameters), isTrue);
        expect(sequential(template, attribute, parameters), before);
        expect(once(template, attribute, parameters), message);
        expect(fill(template, attribute, parameters), message);
      });
    }

    test('the template itself is looked up as before', () {
      expect(
        ValidationMessages.resolve(
          'same',
          locale: 'en',
          attribute: 'a',
          parameters: {'other': 'b'},
          laravelCompat: 12,
        ),
        'The a field must match b.',
      );
      expect(
        ValidationMessages.resolve(
          'same',
          locale: 'en',
          attribute: 'a',
          parameters: {'other': 'b'},
          laravelCompat: 9,
        ),
        'The a and b must match.',
      );
      expect(
        ValidationMessages.resolve(
          'not a key :attribute',
          locale: 'en',
          attribute: 'a',
          laravelCompat: 12,
        ),
        'not a key a',
      );
    });
  });

  group('the built-in messages', () {
    // The message of `same` for an attribute that holds `:other`, whatever
    // the locale and the Laravel the application is compatible with. The
    // lines of a locale other than `en` are the same for every Laravel.
    const expected = {
      ('en', false): 'The a :other b field must match O.',
      ('en', true): 'The a :other b and O must match.',
      ('id', false): 'Kolom a :other b harus sama dengan O.',
      ('id', true): 'Kolom a :other b harus sama dengan O.',
    };
    for (final locale in ['en', 'id']) {
      for (final compat in [8, 9, 10, 11, 12, 13]) {
        test('locale $locale, Laravel $compat: an attribute that holds '
            ':other is shown as it is', () {
          expect(
            ValidationMessages.resolve(
              'same',
              locale: locale,
              attribute: 'a :other b',
              parameters: {'other': 'O'},
              laravelCompat: compat,
            ),
            expected[(locale, compat <= 9)],
          );
        });
      }
    }

    test('locale id through the validator: a custom attribute name that '
        'holds :other is shown as it is', () async {
      final errors = await Validator(
        {'a': 1, 'b': 2},
        {'a': 'same:b'},
        attributes: {'a': 'Nama :other'},
        locale: 'id',
      ).run();
      expect(errors, {
        'a': ['Kolom Nama :other harus sama dengan b.'],
      });
    });

    // With such templates, and names of parameters without a space, no
    // value without a colon forms a placeholder with the text around it:
    // only a value that itself holds a colon can read differently from
    // the replacement as it was.
    test('no template has two colons without a space between them, and '
        'each placeholder ends at a space, a dot, a comma or the end', () {
      final templates = {
        for (final MapEntry(key: locale, value: lines)
            in ValidationMessages.translations.entries)
          for (final MapEntry(:key, :value) in lines.entries)
            '$locale $key': value,
        for (final MapEntry(:key, :value)
            in ValidationMessages.legacyEnglish.entries)
          'legacy $key': value,
      };
      expect(templates.length, greaterThan(200));
      final glued = RegExp(':[^ ]*:');
      final placeholder = RegExp(':[A-Za-z_]+');
      for (final MapEntry(key: name, value: template) in templates.entries) {
        expect(glued.hasMatch(template), isFalse, reason: '$name: $template');
        for (final match in placeholder.allMatches(template)) {
          final next = match.end == template.length ? '' : template[match.end];
          expect(
            ['', ' ', '.', ','],
            contains(next),
            reason: '$name: $template',
          );
        }
      }
    });
  });

  group('against the replacement as it was', () {
    const plainNames = [
      'value',
      'values',
      'other',
      'min',
      'max',
      'attr',
      'attribute',
      'val',
      'o',
      '',
      'a.b',
      'x*',
      r'$1',
      '(v)',
      '[w]',
      r'\d',
    ];
    const colonNames = ['a', 'b', 'a:b', 'b:', ':', 'value', ''];
    const literals = [
      'The ',
      ' field must be ',
      ' and ',
      ' when ',
      '.',
      ' ',
      's',
      'ue',
      'es',
      'ther',
      'tribute',
      'x',
      'b',
      '%',
      '-',
      ':',
      '::',
      ':nope',
      ':Attribute',
      ':ATTRIBUTE',
      ':va',
      ':val',
      ':oth',
      ':mi',
      ':attr-',
      ':attribute',
      ':attribute',
    ];
    // Without a colon. The lower case ones can complete a name.
    const words = [
      'Name',
      'USER ID',
      '42',
      'X Y',
      'É',
      '',
      '',
      's',
      'ue',
      'ther',
      'es',
      'tribute',
      'n',
      'value',
      'other',
      'attribute',
      r'$1',
      '.b',
      '*',
    ];
    const objects = <Object?>[
      7,
      2.5,
      null,
      true,
      ['a', 'b'],
    ];
    // Text a value can bring in that looks like a placeholder.
    const marks = [
      ':other',
      ':attribute',
      ':values',
      ':value',
      ':min',
      ':',
      '::',
      ':nope',
      ':a.b',
    ];

    T pick<T>(Random random, List<T> from) => from[random.nextInt(from.length)];

    /// The names of up to four parameters, in the order of their map.
    List<String> some(Random random, List<String> names) =>
        ([...names]..shuffle(random)).take(random.nextInt(5)).toList();

    /// Literal text and placeholders, mostly of the [given] parameters,
    /// one after the other with nothing in between.
    String template(Random random, List<String> names, List<String> given) => [
      for (var i = random.nextInt(10); i > 0; i--)
        switch (random.nextInt(6)) {
          0 || 1 => pick(random, literals),
          2 => ':${pick(random, names)}',
          _ => ':${pick(random, [...given, 'attribute'])}',
        },
    ].join();

    String word(Random random) => random.nextInt(4) == 0
        ? String.fromCharCodes([
            for (var i = random.nextInt(7); i > 0; i--)
              pick(random, 'AB ab.1\$*()'.codeUnits),
          ])
        : pick(random, words);

    Object? value(Random random) =>
        random.nextInt(5) == 0 ? pick(random, objects) : word(random);

    /// Text with placeholders in it, mostly of the [given] parameters.
    String marked(Random random, List<String> given) => [
      for (var i = 1 + random.nextInt(4); i > 0; i--)
        switch (random.nextInt(4)) {
          0 => word(random),
          1 => pick(random, marks),
          _ => ':${pick(random, [...given, 'attribute'])}',
        },
    ].join();

    test('values without a colon: the same wherever only the template '
        'was read', () {
      final random = Random(20261130);
      var same = 0;
      var joined = 0;
      for (var i = 0; i < 6000; i++) {
        final names = some(random, plainNames);
        final text = template(random, plainNames, names);
        final attribute = word(random);
        final given = {for (final name in names) name: value(random)};
        final reason = '"$text" with "$attribute" and $given';
        expect(attribute.contains(':'), isFalse, reason: reason);
        expect(
          given.values.any((value) => '$value'.contains(':')),
          isFalse,
          reason: reason,
        );
        final message = fill(text, attribute, given);
        expect(message, once(text, attribute, given), reason: reason);
        if (readsInsertedText(text, attribute, given)) {
          // Without a colon in the values, only this: a value completed a
          // placeholder with the text next to it.
          joined++;
        } else {
          expect(message, sequential(text, attribute, given), reason: reason);
          same++;
        }
      }
      expect(same, greaterThanOrEqualTo(5000));
      expect(joined, greaterThan(0));
      expect(same + joined, 6000);
    });

    test('names with a colon: the same wherever only the template '
        'was read', () {
      final random = Random(20261201);
      var same = 0;
      for (var i = 0; i < 3000; i++) {
        final names = some(random, colonNames);
        final text = template(random, colonNames, names);
        final attribute = word(random);
        final given = {for (final name in names) name: value(random)};
        if (readsInsertedText(text, attribute, given)) {
          continue;
        }
        expect(
          fill(text, attribute, given),
          sequential(text, attribute, given),
          reason: '"$text" with "$attribute" and $given',
        );
        same++;
      }
      expect(same, greaterThanOrEqualTo(2500));
    });

    test('an attribute that holds the placeholder of a parameter: each '
        'placeholder of the template once, the attribute as it is', () {
      final random = Random(20261202);
      for (var i = 0; i < 2000; i++) {
        // Parameters without a colon, so only the attribute brings one in.
        final names = some(random, plainNames);
        if (names.isEmpty) {
          names.add('other');
        }
        final given = {for (final name in names) name: value(random)};
        final attribute =
            '${word(random)}:${pick(random, names)}${word(random)}';
        final text =
            '${template(random, plainNames, names)}:attribute'
            '${template(random, plainNames, names)}';
        final reason = '"$text" with "$attribute" and $given';
        final message = fill(text, attribute, given);
        final before = sequential(text, attribute, given);
        expect(
          readsInsertedText(text, attribute, given),
          isTrue,
          reason: reason,
        );
        expect(message, once(text, attribute, given), reason: reason);
        expect(message, contains(attribute), reason: reason);
        expect(message, isNot(before), reason: reason);
        // The old replacement went on inside the attribute.
        expect(
          count(message, ':'),
          greaterThan(count(before, ':')),
          reason: reason,
        );
      }
    });

    test('values that hold placeholders: each placeholder of the template '
        'once, the values as they are', () {
      final random = Random(20261203);
      var differ = 0;
      for (var i = 0; i < 3000; i++) {
        final names = some(random, plainNames);
        final text = template(random, plainNames, names);
        final attribute = marked(random, names);
        final given = {
          for (final name in names)
            name: random.nextBool() ? marked(random, names) : value(random),
        };
        final reason = '"$text" with "$attribute" and $given';
        final message = fill(text, attribute, given);
        final before = sequential(text, attribute, given);
        expect(message, once(text, attribute, given), reason: reason);
        if (readsInsertedText(text, attribute, given)) {
          if (message != before) {
            differ++;
          }
        } else {
          expect(message, before, reason: reason);
        }
      }
      expect(differ, greaterThan(500));
    });
  });

  group('through the validator', () {
    /// The one message of [attribute].
    Future<String> message(
      Map<String, Object?> data,
      Map<String, Object> rules,
      String attribute, {
      Map<String, String> messages = const {},
      Map<String, String> attributes = const {},
    }) async {
      final errors = await Validator(
        data,
        rules,
        messages: messages,
        attributes: attributes,
      ).run();
      expect(errors.keys, contains(attribute));
      return errors[attribute]!.single;
    }

    /// [message] names [key] whole, [copies] times at most, and holds no
    /// other text of it: without those names it is a short sentence with
    /// no colon left.
    void expectVerbatim(
      String message,
      String key,
      String unit, {
      required int copies,
    }) {
      final names = count(message, key);
      expect(names, inInclusiveRange(1, copies));
      expect(count(message, unit), names * count(key, unit));
      final rest = message.replaceAll(key, '');
      expect(rest, isNot(contains(':')));
      expect(rest.length, lessThan(120));
      expect(message.length, lessThan(20000));
    }

    test('same: a key of the input that holds :other', () async {
      final key = ':other' * 1000;
      final text = await message(
        {
          'items': {
            key: {'x': 'p', 'b': 'q'},
          },
        },
        {'items.*.x': 'same:items.*.b'},
        'items.$key.x',
      );
      expect(text, startsWith('The items.$key.x field must match items.'));
      expectVerbatim(text, key, ':other', copies: 2);
    });

    // The item `*` is the other field read as it is written, so the rule
    // fails for the item with the long key whichever way `items.*.b` is
    // read.
    test('required_if: a key of the input that holds :other', () async {
      final key = ':other' * 1000;
      final text = await message(
        {
          'items': {
            key: {'b': 1},
            '*': {'b': 1},
          },
        },
        {'items.*.x': 'required_if:items.*.b,1'},
        'items.$key.x',
      );
      expect(text, startsWith('The items.$key.x field is required when '));
      expect(text, endsWith(' is 1.'));
      expectVerbatim(text, key, ':other', copies: 2);
    });

    test('required_if: a key that holds :other and :value', () async {
      final key = ':other:value' * 500;
      final text = await message(
        {
          'kind': 1,
          'items': {key: <String, Object?>{}},
        },
        {'items.*.x': 'required_if:kind,1'},
        'items.$key.x',
      );
      expect(text, 'The items.$key.x field is required when kind is 1.');
    });

    test(
      'in with a long list: a key of the input that holds :values',
      () async {
        final key = ':values' * 1000;
        final words = [for (var i = 0; i < 400; i++) 'word$i'].join(',');
        final text = await message(
          {
            'items': {
              key: {'x': 'zzz'},
            },
          },
          {'items.*.x': 'in:$words'},
          'items.$key.x',
        );
        expect(text, 'The selected items.$key.x is invalid.');
        expectVerbatim(text, key, ':values', copies: 1);
      },
    );

    test('required_with: a key of the input that holds :values', () async {
      final key = ':values' * 1000;
      final text = await message(
        {
          'items': {
            key: {'b': 1},
            '*': {'b': 1},
          },
        },
        {'items.*.x': 'required_with:items.*.b'},
        'items.$key.x',
      );
      expect(text, startsWith('The items.$key.x field is required when '));
      expect(text, endsWith(' is present.'));
      expectVerbatim(text, key, ':values', copies: 2);
    });

    test('required_with: a key that holds :values, another field', () async {
      final key = ':values' * 1000;
      final text = await message(
        {
          'kind': 1,
          'items': {key: <String, Object?>{}},
        },
        {'items.*.x': 'required_with:kind'},
        'items.$key.x',
      );
      expect(text, 'The items.$key.x field is required when kind is present.');
    });

    test('a custom attribute name that holds :other', () async {
      expect(
        await message(
          {'a': 1, 'b': 2},
          {'a': 'same:b'},
          'a',
          attributes: {'a': 'First :other'},
        ),
        'The First :other field must match b.',
      );
      expect(
        await message(
          {
            'items': {
              'k': {'x': 'p', 'b': 'q'},
            },
          },
          {'items.*.x': 'same:b'},
          'items.k.x',
          attributes: {'items.*.x': 'Entry :other :attribute'},
        ),
        'The Entry :other :attribute field must match b.',
      );
    });

    // The replacement as it was put the rule's maximum into the name:
    // `The Range (min5) field must be between 1 and 5.`
    test('the custom attribute name Range (min:max) under between: the '
        'name as it is written', () async {
      expect(
        await message(
          {'range': 50},
          {'range': 'integer|between:1,5'},
          'range',
          attributes: {'range': 'Range (min:max)'},
        ),
        'The Range (min:max) field must be between 1 and 5.',
      );
      expect(
        sequential(
          'The :attribute field must be between :min and :max.',
          'Range (min:max)',
          {'min': 1, 'max': 5},
        ),
        'The Range (min5) field must be between 1 and 5.',
      );
    });

    test('a rule value that holds :attribute', () async {
      expect(
        await message(
          {'name': 'zzz'},
          {'name': 'starts_with::attribute,x'},
          'name',
        ),
        'The name field must start with one of the following: :attribute, x.',
      );
    });

    test(
      'a custom message: its placeholders once, the rest as it is',
      () async {
        expect(
          await message(
            {'a': 1, 'b': 2},
            {'a': 'same:b'},
            'a',
            messages: {'a.same': ':attribute/:other/:nope/:/:other:attribute'},
            attributes: {'a': ':other'},
          ),
          ':other/b/:nope/:/b:other',
        );
      },
    );

    test('the message grows with the key, not with its square', () async {
      final lengths = <int>[];
      for (final repeat in [500, 1000, 2000]) {
        final key = ':other' * repeat;
        final text = await message(
          {
            'items': {
              key: {'x': 'p', 'b': 'q'},
            },
          },
          {'items.*.x': 'same:items.*.b'},
          'items.$key.x',
        );
        expect(text.length, lessThanOrEqualTo(2 * key.length + 100));
        lengths.add(text.length);
      }
      // The same number of characters for each `:other` more.
      expect(lengths[2] - lengths[1], 2 * (lengths[1] - lengths[0]));
    });
  });
}
