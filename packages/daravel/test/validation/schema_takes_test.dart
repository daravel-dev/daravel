import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/rule_catalog.dart';

/// The JSON schema of random rules is a valid one (dialect 2020-12), and
/// takes each input that the validator takes, when the input has its values
/// as JSON writes them (a number for `integer`, not its text). Two things the
/// schema leaves out on purpose, and no input here has: a field without rules
/// of its own is what the rules below it make of it, where the server also
/// takes null; an ignored field, and what confirms it, is as its other rules
/// say, and what confirms a field that was not sent as if it was. Nor has one
/// a number for an `in` without a type, whose values stay as written.
void main() {
  const rounds = 1500;

  test('of random rules, it takes what the validator takes', () async {
    final refused = <String>[];
    var taken = 0;
    for (var seed = 0; seed < rounds; seed++) {
      final random = Random(seed);
      final fields = _fields(random);
      final rules = {
        for (final field in fields..shuffle(random)) field.key: field.rules,
      };
      final schema = jsonDecode(
        jsonEncode(rulesToJsonSchema(rules)),
      ) as Map<String, Object?>;
      if (_invalid(schema) case final String why) {
        refused.add('seed $seed: $why\n  $rules\n  ${jsonEncode(schema)}');
        continue;
      }
      for (var i = 0; i < 25; i++) {
        final input = _input(random, fields);
        if (!await Validator(input, rules).passes()) {
          continue;
        }
        taken++;
        if (_refusal(schema, input) case final String why) {
          refused.add(
            'seed $seed: $why\n  $rules\n  ${jsonEncode(input)}\n'
            '  ${jsonEncode(schema)}',
          );
          break;
        }
      }
    }
    expect(refused.take(12).join('\n'), isEmpty, reason: '${refused.length}');
    expect(taken, greaterThan(rounds)); // The inputs do pass.
  });

  test('of each rule there is, it is valid and takes its value', () {
    // The catalog has the text of a number or boolean for these.
    const texts = {'int', 'bool'};
    final refused = <String>[];
    for (final MapEntry(key: name, value: of) in ruleCatalog().entries) {
      final own = of.rule is List ? of.rule as List<Object> : [of.rule];
      for (final beside in const [
        <Object>[],
        ['nullable'],
        ['required'],
        ['string'],
        ['integer', 'min:1.5'],
      ]) {
        final schema = jsonDecode(
          jsonEncode(
            rulesToJsonSchema({
              ruleKey: [...beside, ...own],
            }),
          ),
        ) as Map<String, Object?>;
        final item = of.item(0);
        final why =
            _invalid(schema) ??
            (beside.isEmpty &&
                    !of.needs.contains(Need.upload) &&
                    !texts.contains(name)
                ? _refusal(schema, {
                    'items': [item],
                  })
                : null);
        if (why != null) {
          refused.add('$name beside $beside: $why ${jsonEncode(schema)}');
        }
      }
    }
    expect(refused.join('\n'), isEmpty);
  });
}

typedef _Field = ({String key, String rules, List<Object?> values});

List<_Field> _fields(Random random) {
  T one<T>(List<T> of) => of[random.nextInt(of.length)];
  const names = ['a', 'b', 'c', 'd', 'e'];
  final keys = {
    for (final name in names)
      if (random.nextBool()) name,
    if (random.nextInt(3) == 0) 'c.x',
    if (random.nextInt(4) == 0) 'c.y.z',
    if (random.nextInt(3) == 0) 'd.*',
    if (random.nextInt(4) == 0) 'e.*.x',
    if (random.nextInt(4) == 0) 'e.*.y',
    if (random.nextInt(5) == 0) 'a_confirmation',
  };
  return [
    for (final key in keys.isEmpty ? {'a'} : keys)
      () {
        final below = switch (key) {
          'c' => keys.any((key) => key.startsWith('c.')) ? 'map' : null,
          'd' => keys.contains('d.*') ? 'list' : null,
          'e' => keys.any((key) => key.startsWith('e.')) ? 'list' : null,
          _ => null,
        };
        final (type, values) = below == null
            ? one(_types)
            : (one(['array', below, '']), const <Object?>[]);
        final other = one(names);
        final parts = [
          one([
            '', '', 'required', 'nullable', 'nullable', 'sometimes', //
            'present', 'filled', 'required|nullable', 'present|nullable',
            'required_with:$other', 'required_if:$other,1',
            'exclude_if:$other,1', 'exclude_with:$other',
          ]),
          ...type.split('|'),
          if (below == null && random.nextInt(3) == 0)
            one([
              'min:1', 'min:1.5', 'min:-1', 'max:3', 'max:2.5', 'max:0', //
              'between:1,3', 'between:0.5,2.5', 'size:2',
            ]),
          if (random.nextInt(4) == 0)
            one([
              'confirmed',
              if (!key.contains('.')) 'confirmed:$other',
              if (!key.contains('.')) 'confirmed:repeat',
              'bail',
            ]),
        ].where((part) => part.isNotEmpty).toList();
        if (parts.any((part) => part.startsWith('exclude'))) {
          parts.removeWhere((part) => part.startsWith('confirmed'));
        }
        if (random.nextInt(3) == 0) {
          parts.shuffle(random);
        }
        // What confirms is the scalar that its field is, no list or map.
        parts.removeWhere(
          (part) =>
              part == 'confirmed:$other' &&
              (below != null || keys.any((key) => key.startsWith('$other.'))),
        );
        return (
          key: key,
          rules: parts.isEmpty ? 'bail' : parts.join('|'),
          values: values,
        );
      }(),
  ];
}

const List<Object?> _texts = ['a', 'ab', 'abc', 'AB', 'abcd', '1', '12', 'é'];
const List<Object?> _numbers = [1, 2, 3, 12, 1234, -1, 0];

/// Types, each with values as JSON has them.
const List<(String, List<Object?>)> _types = [
  ('', [..._texts, ..._numbers, true]),
  ('string', _texts),
  ('string', _texts),
  ('integer', _numbers),
  ('numeric', [..._numbers, 1.5, 2.5]),
  ('boolean', [true, false]),
  ('accepted', [true, 1, 'yes']),
  ('string|numeric', ['1', '12', '2.5']),
  ('string|integer', ['1', '12', '123']),
  ('string|digits:2', ['12', '34']),
  ('string|numeric|digits:2', ['12', '34']),
  ('digits:2', ['12', 12]),
  ('integer|digits:2', [12, 34]),
  ('integer|digits_between:1,2', [1, 12]),
  ('regex:/^[a-z]+\$/i', _texts),
  ('regex:/^[a-z]+\$/', _texts),
  ('regex:/^\\d+\$/', ['1', '12']),
  ('string|alpha', _texts),
  ('alpha_num', _texts),
  ('string|in:a,ab', _texts),
  ('in:a,1,ab', ['a', '1', 'ab']),
  ('integer|in:1,2', _numbers),
  ('string|numeric|in:1,12', ['1', '12']),
  ('integer|date_format:Y', [1234, 2026]),
  ('numeric|decimal:1', [1.5, 2.5]),
  ('date', ['2026-01-02']),
  (
    'array',
    [
      ['a'],
      ['a', 'b'],
      <Object?>[],
      {'x': 1},
    ],
  ),
  (
    'list',
    [
      ['a'],
      [1, 2],
    ],
  ),
  (
    'map',
    [
      {'x': 1},
      {'x': 1, 'y': 'b'},
    ],
  ),
  (
    'array|in:a,b',
    [
      ['a'],
      ['b', 'a'],
      {'x': 'a'},
    ],
  ),
];

Map<String, Object?> _input(Random random, List<_Field> fields) {
  final of = {for (final field in fields) field.key: field};
  bool below(String key) => of.keys.any((other) => other.startsWith('$key.'));
  const gone = Object();
  Object? value(String key) {
    final roll = random.nextInt(12);
    if (roll == 0) {
      return gone;
    }
    if (roll == 1 &&
            (of[key]?.rules.split('|').any(_saysType.contains) ?? false) ||
        roll == 1 && !below(key) && of.containsKey(key)) {
      return null;
    }
    if (below('$key.*') || of.containsKey('$key.*')) {
      return [
        for (var i = random.nextInt(3); i > 0; i--)
          if (value('$key.*') case final Object? value
              when !identical(value, gone))
            value,
      ];
    }
    if (below(key)) {
      return {
        for (final name in const ['x', 'y', 'z'])
          if (of.containsKey('$key.$name') || below('$key.$name'))
            if (value('$key.$name') case final Object? value
                when !identical(value, gone)) ...{
              name: value,
              if (of['$key.$name']?.rules.split('|').contains('confirmed') ??
                  false)
                if (random.nextInt(8) > 0) '${name}_confirmation': value,
            },
      };
    }
    final values = of[key]?.values ?? _types.first.$2;
    return values.isEmpty ? null : values[random.nextInt(values.length)];
  }

  final input = <String, Object?>{
    for (final name in const ['a', 'b', 'c', 'd', 'e'])
      if (of.containsKey(name) || below(name) || random.nextInt(6) == 0)
        if (value(name) case final Object? value when !identical(value, gone))
          name: value,
  };
  // What confirms a field repeats it, and is not sent without it.
  final confirming = {
    for (final field in fields)
      for (final rule in field.rules.split('|'))
        if (rule.startsWith('confirmed') && !field.key.contains('.'))
          field.key: rule.contains(':')
              ? rule.split(':').last
              : '${field.key}_confirmation',
  };
  input.removeWhere(
    (key, _) => !of.containsKey(key) && confirming.containsValue(key),
  );
  for (final MapEntry(key: field, value: target) in confirming.entries) {
    final values = of[target]?.values ?? [input[field]];
    if (input.containsKey(field) &&
        values.contains(input[field]) &&
        random.nextInt(8) > 0) {
      input[target] = input[field];
    }
  }
  return input;
}

const _saysType = {'array', 'list', 'map', 'nullable'};

const _known = {
  'null', 'boolean', 'object', 'array', 'number', 'string', 'integer', //
};

/// Why [schema] is no JSON Schema of the dialect 2020-12; null when it is.
String? _invalid(Object? schema, [String at = '#']) {
  if (schema is! Map<String, Object?>) {
    return '$at is no schema';
  }
  for (final MapEntry(:key, :value) in schema.entries) {
    final wrong = switch (key) {
      'type' => switch (value) {
        final String type => !_known.contains(type),
        final List<Object?> types =>
          types.isEmpty ||
              types.toSet().length != types.length ||
              !types.every(_known.contains),
        _ => true,
      },
      'required' =>
        value is! List<Object?> ||
            value.toSet().length != value.length ||
            !value.every((name) => name is String),
      'enum' =>
        value is! List<Object?> ||
            value.isEmpty ||
            {for (final one in value) jsonEncode(one)}.length != value.length,
      'minLength' ||
      'maxLength' ||
      'minItems' ||
      'maxItems' ||
      'minProperties' ||
      'maxProperties' => value is! num || value < 0 || value % 1 != 0,
      'minimum' || 'maximum' => value is! num,
      'pattern' => value is! String || !_isPattern(value),
      'description' || 'format' => value is! String,
      'nullable' => value is! bool,
      'properties' || 'items' || 'additionalProperties' => false,
      _ => true,
    };
    if (wrong) {
      return '$at/$key is $value';
    }
  }
  if (schema['properties'] case final Map<String, Object?> properties) {
    for (final MapEntry(:key, :value) in properties.entries) {
      if (_invalid(value, '$at/$key') case final String why) {
        return why;
      }
    }
  }
  for (final key in const ['items', 'additionalProperties']) {
    if (schema.containsKey(key)) {
      if (_invalid(schema[key], '$at/$key') case final String why) {
        return why;
      }
    }
  }
  return null;
}

/// The dialect asks for a regular expression of ECMA-262 with `u`.
bool _isPattern(String pattern) {
  try {
    RegExp(pattern, unicode: true);
    return true;
  } on FormatException {
    return false;
  }
}

/// Why [schema] refuses [value]; null when it takes it.
String? _refusal(Map<String, Object?> schema, Object? value, [String at = '']) {
  if ('${schema['description']}'.contains('Ignored')) {
    return null;
  }
  bool isType(Object? type) => switch (type) {
    'null' => value == null,
    'boolean' => value is bool,
    'object' => value is Map,
    'array' => value is List,
    'number' => value is num,
    'string' => value is String,
    _ => value is num && value % 1 == 0,
  };
  final wrong = [
    for (final MapEntry(:key, value: want) in schema.entries)
      if (!switch ((key, value)) {
        ('type', _) => want is List ? want.any(isType) : isType(want),
        ('enum', _) => (want! as List<Object?>).any(
          (one) => jsonEncode(one) == jsonEncode(value),
        ),
        ('minimum', final num value) => value >= (want! as num),
        ('maximum', final num value) => value <= (want! as num),
        ('minLength', final String value) =>
          value.runes.length >= (want! as num),
        ('maxLength', final String value) =>
          value.runes.length <= (want! as num),
        ('minItems', final List<Object?> value) =>
          value.length >= (want! as num),
        ('maxItems', final List<Object?> value) =>
          value.length <= (want! as num),
        ('pattern', final String value) => RegExp(
          want! as String,
          unicode: true,
        ).hasMatch(value),
        ('required', final Map<Object?, Object?> value) =>
          (want! as List<Object?>).every(value.containsKey),
        _ => true,
      })
        '$at/$key',
  ];
  if (wrong.isNotEmpty) {
    return '${wrong.join(', ')} refuses ${jsonEncode(value)}';
  }
  final properties = schema['properties'] as Map<String, Object?>? ?? const {};
  final members = switch (value) {
    final Map<Object?, Object?> value => {
      for (final MapEntry(:key, value: member) in value.entries)
        '$key': (properties[key] ?? schema['additionalProperties'], member),
    },
    final List<Object?> value => {
      for (final (i, member) in value.indexed) '$i': (schema['items'], member),
    },
    _ => const <String, (Object?, Object?)>{},
  };
  for (final MapEntry(:key, value: (of, member)) in members.entries) {
    if (of is Map<String, Object?>) {
      if (_refusal(of, member, '$at/$key') case final String why) {
        return why;
      }
    }
  }
  return null;
}
