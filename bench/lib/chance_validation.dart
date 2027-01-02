import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'chance.dart';

/// Rules and input by chance: `{'kind': 'validation', 'rules': {...}, 'data':
/// {...}}`. Compared are what passes, `validated()`, and the 422 body with
/// its keys and texts in their order.
final class ValidationByChance implements Chance {
  /// What both sides make first, for `exists` and `unique`.
  static const List<String> tables = [
    'drop table if exists things',
    'create table things (id int primary key, code varchar(40), n int, '
        'label varchar(40))',
    "insert into things values (1, 'abc', 1, 'one'), (2, 'ABC', 1, 'two'), "
        "(3, 'a b', null, null), (4, '5', 5, 'five'), (5, '05', 5, ''), "
        "(6, 'é', 6, 'É'), (7, '1.5', 0, 'x'), (8, '', -3, 'abc'), "
        "(9, 'null', 9, 'NULL'), (10, '1', 12, 'a')",
  ];

  static const List<String> _fields = [
    'name', 'email', 'age', 'first_name', 'starts_at', 'ends_at', 'flag', //
    'tags', 'kind',
  ];
  static const List<String> _nested = [
    'user', 'user.name', 'user.age', 'user.home.city', r'a\.b', //
  ];
  static const List<String> _wild = [
    'tags.*', 'items.*', 'items.*.name', 'items.*.qty', 'items.*.tags.*', //
    'items.*.kind',
  ];

  static const List<Object?> _values = [
    null, '', '   ', '0', '1', '5', '05', '1.0', '1.50', '-3', '+5', '.5', //
    '5.', '1e3', ' 7 ', '12345', '0x1A', 'abc', 'ABC', 'Abc', 'a', 'é',
    'ÉCOLE', 'école', '日本語', 'a b', 'a-b_c', 'a_1', 'null', '😀', //
    'true', 'false', 'on', 'off', 'yes', 'no', 'TRUE', //
    0, 1, 5, -3, 12, 1.5, 0.1, 1.0, 100000000000, 1e25, true, false, //
    '2026-01-15', '2026-02-30', '2027-12-31', '2026-01-15 10:30:00',
    '2026-01-15T10:30:00Z', '2026-01-15T10:30:00+08:00', '15/01/2026', //
    'budi@example.com', 'a b@example.com', 'é@example.com', 'x@localhost',
    '.a@example.com', '"a b"@example.com', 'a@b', //
    'https://example.com/a?b=c', 'http://localhost', //
    'example.com', 'https://', '127.0.0.1', '::1', '256.1.1.1', '1.2.3', //
    '9b2f4c1e-5f0a-4c8e-8b1a-0d9e6f7a8b9c',
    '01ARZ3NDEKTSV4RRFFQ69G5FAV', '{"a":1}', '[1,', '"x"', '#fff', //
    '#12345678', 'fff', '00:1A:2b:3c:4D:5e', '00-1A-2B-3C-4D-5E',
    'Asia/Makassar', 'UTC', 'asia/makassar', 'Mars/Base', //
  ];

  static const List<Object?> _lists = [
    <Object?>[],
    <Object?>['a'],
    <Object?>['a', 'b', 'a'],
    <Object?>['a', 'A'],
    <Object?>[1, '1', 2],
    <Object?>[1, 2, 3],
    <Object?>[null],
    <Object?>['', 'abc'],
    <String, Object?>{'x': 1},
    <String, Object?>{'x': null, 'y': '2'},
    <String, Object?>{'name': 'abc', 'age': 5},
  ];

  static const List<String> _plain = [
    'required', 'nullable', 'sometimes', 'bail', 'present', 'filled', //
    'prohibited', 'accepted', 'declined', 'string', 'integer', 'int',
    'numeric', 'boolean', 'bool', 'array', 'list', 'email', 'url', 'uuid', //
    'ulid', 'ip', 'ipv4', 'ipv6', 'json', 'alpha', 'alpha_num', 'alpha_dash',
    'ascii', 'lowercase', 'uppercase', 'hex_color', 'mac_address', 'missing', //
    'exclude', 'distinct', 'confirmed', 'date', 'timezone',
    'integer:strict', 'numeric:strict', 'boolean:strict', 'alpha:ascii', //
    'alpha_num:ascii', 'alpha_dash:ascii', 'distinct:strict',
    'distinct:ignore_case', 'uuid:4', 'encoding:UTF-8',
  ];

  static const _sizes = {
    'min', 'max', 'size', 'between', 'gt', 'gte', 'lt', 'lte', //
  };
  static const _numbers = {'numeric', 'integer', 'int', 'decimal'};
  static const _dated = {
    'after', 'after_or_equal', 'before', 'before_or_equal', 'date_equals', //
  };
  static const _excluding = {
    'exclude', 'exclude_if', 'exclude_unless', 'exclude_with', //
    'exclude_without',
  };

  String _other(Random random) =>
      random.one(random.chance(80) ? _fields : const ['user.name', 'user']);

  String _word(Random random) => random.one(const [
    'abc', 'ABC', '5', '1', '0', '1.5', 'a', 'é', 'null', 'true', 'false', //
  ]);

  String _words(Random random) => [
    for (var i = random.from(1, 3); i > 0; i--)
      random.one(const ['abc', 'ABC', '5', '1', 'a', 'é', 'b', '1.5', 'null']),
  ].join(',');

  String _number(Random random) =>
      random.one(const ['0', '1', '2', '3', '5', '12', '1.5', '-3']);

  String _date(Random random) => random.one(const [
    '2026-01-15', '2026-01-16', '2027-12-31', '2020-02-29', 'today', //
    'tomorrow', 'starts_at', 'ends_at',
  ]);

  String _ruleWithParameters(Random random) {
    final name = random.one(const [
      'min', 'max', 'size', 'between', 'gt', 'gte', 'lt', 'lte', 'digits', //
      'digits_between', 'min_digits', 'max_digits', 'decimal', 'multiple_of',
      'in', 'not_in', 'starts_with', 'ends_with', 'doesnt_start_with', //
      'doesnt_end_with', 'contains', 'doesnt_contain', 'regex', 'not_regex',
      'same', 'different', 'in_array', 'in_array_keys', 'array', //
      'required_array_keys', 'date_format', 'after', 'after_or_equal',
      'before', 'before_or_equal', 'date_equals', //
      'required_if', 'required_unless', 'required_with', 'required_with_all',
      'required_without', 'required_without_all', 'required_if_accepted', //
      'required_if_declined', 'accepted_if', 'declined_if', 'prohibited_if',
      'prohibited_unless', 'prohibits', 'prohibited_if_accepted', //
      'prohibited_if_declined', 'missing_if', 'missing_unless',
      'missing_with', 'missing_with_all', 'present_if', 'present_unless', //
      'present_with', 'present_with_all', 'exclude_if', 'exclude_unless',
      'exclude_with', 'exclude_without', 'exists', 'unique', 'confirmed', //
    ]);
    final int low = random.nextInt(4);
    return switch (name) {
      'min' || 'max' || 'size' || 'multiple_of' => '$name:${_number(random)}',
      'between' => '$name:$low,${low + random.nextInt(4)}',
      'gt' ||
      'gte' ||
      'lt' ||
      'lte' => '$name:${random.chance(50) ? _number(random) : _other(random)}',
      'digits' || 'min_digits' || 'max_digits' => '$name:$low',
      'digits_between' => '$name:$low,${low + random.nextInt(3)}',
      'decimal' => random.chance(50) ? '$name:$low' : '$name:$low,${low + 1}',
      'regex' || 'not_regex' =>
        '$name:${random.one(const ['/^[a-z]+\$/', '/^[a-z]+\$/i', '/\\d/', '/^.{1,3}\$/u', '/^\\w+\$/'])}',
      'same' || 'different' || 'prohibits' => '$name:${_other(random)}',
      'in_array' => '$name:${random.one(const ['tags.*', 'items.*.name'])}',
      'in_array_keys' || 'array' || 'required_array_keys' =>
        '$name:${random.one(const ['x', 'x,y', 'name,age', '0'])}',
      'date_format' =>
        '$name:${random.one(const ['Y-m-d', 'd/m/Y', 'Y-m-d H:i:s', 'H:i', 'Y-m-d\\TH:i:sP'])}',
      'after' ||
      'after_or_equal' ||
      'before' ||
      'before_or_equal' ||
      'date_equals' => '$name:${_date(random)}',
      'required_if' ||
      'required_unless' ||
      'accepted_if' ||
      'declined_if' ||
      'prohibited_if' ||
      'prohibited_unless' ||
      'missing_if' ||
      'missing_unless' ||
      'present_if' ||
      'present_unless' ||
      'exclude_if' ||
      'exclude_unless' =>
        '$name:${_other(random)},${_word(random)}'
            '${random.chance(30) ? ',${_word(random)}' : ''}',
      'required_if_accepted' ||
      'required_if_declined' ||
      'prohibited_if_accepted' ||
      'prohibited_if_declined' ||
      'exclude_with' ||
      'exclude_without' ||
      'confirmed' => '$name:${_other(random)}',
      'exists' =>
        '$name:${random.one(const ['things,code', 'things,id', 'things,n', 'things,label'])}',
      'unique' =>
        '$name:${random.one(const ['things,code', 'things,id', 'things,n', 'things,code,1', 'things,code,1,id', 'things,label,NULL,id,n,5'])}',
      'required_with' ||
      'required_with_all' ||
      'required_without' ||
      'required_without_all' ||
      'missing_with' ||
      'missing_with_all' ||
      'present_with' ||
      'present_with_all' =>
        '$name:${[for (var i = random.from(1, 2); i > 0; i--) _other(random)].join(',')}',
      _ => '$name:${_words(random)}',
    };
  }

  String _rules(Random random) => {
    for (var i = random.from(1, 5); i > 0; i--)
      random.chance(40) ? random.one(_plain) : _ruleWithParameters(random),
  }.join('|');

  Object? _value(Random random) =>
      random.chance(82) ? random.one(_values) : random.one(_lists);

  @override
  List<String> before(Case one, String driver) => const [];

  @override
  Case make(Random random) {
    Case? made;
    for (var i = 0; i < 200; i++) {
      made = _make(random);
      if (isFair(made)) {
        return made;
      }
    }
    return {...made!, 'rules': <String, Object?>{}};
  }

  Case _make(Random random) {
    final keys = [
      ...random.some(_fields, random.from(1, 4)),
      if (random.chance(30)) ...random.some(_nested, random.from(1, 2)),
      // Laravel checks the keys with an asterisk last, wherever they stand.
      if (random.chance(35)) ...random.some(_wild, random.from(1, 2)),
    ];
    final data = <String, Object?>{};
    for (final field in random.some(_fields, random.from(1, 6))) {
      data[field] = _value(random);
    }
    for (final key in keys) {
      if (_fields.contains(key) && random.chance(70)) {
        data[key] = _value(random);
        if (random.chance(20)) {
          data['${key}_confirmation'] = random.chance(70)
              ? data[key]
              : _value(random);
        }
      }
    }
    if (random.chance(30)) {
      data[r'a.b'] = _value(random);
    }
    if (keys.any((key) => key.startsWith('user')) || random.chance(10)) {
      data['user'] = random.chance(85)
          ? {
              if (random.chance(80)) 'name': _value(random),
              if (random.chance(70)) 'age': _value(random),
              if (random.chance(40))
                'home': {if (random.chance(70)) 'city': _value(random)},
            }
          : _value(random);
    }
    if (keys.any((key) => key.startsWith('items')) || random.chance(10)) {
      data['items'] = random.chance(90)
          ? [
              for (var i = random.from(0, 3); i > 0; i--)
                random.chance(90)
                    ? {
                        if (random.chance(80)) 'name': _value(random),
                        if (random.chance(80)) 'qty': _value(random),
                        if (random.chance(50)) 'kind': _value(random),
                        if (random.chance(40)) 'tags': random.one(_lists),
                      }
                    : _value(random),
            ]
          : _value(random);
    }
    if (keys.contains('tags.*') || random.chance(10)) {
      data['tags'] = random.one(_lists);
    }
    return {
      'kind': 'validation',
      'rules': {for (final key in keys) key: _rules(random)},
      'data': data,
    };
  }

  /// What the guide (validation.md, "Where Daravel differs from Laravel")
  /// says is done otherwise is not asked.
  @override
  bool isFair(Case one) {
    final rules = one['rules']! as Map<String, Object?>;
    final data = one['data']! as Map<String, Object?>;
    final texts = [for (final text in rules.values) '$text'.split('|')];
    final names = [
      for (final list in texts)
        {for (final rule in list) rule.split(':').first},
    ];
    final asksBoolean = names.any(
      (names) => names.contains('boolean') || names.contains('bool'),
    );
    if (asksBoolean && _any(data, _isLooseBoolean)) {
      return false;
    }
    final keys = [...rules.keys];
    for (final (i, key) in keys.indexed) {
      // Laravel leaves what is excluded in sight of the rules after it, and
      // `required_if:flag,true` knows a `boolean` by this name alone, also
      // where the field names itself.
      if (names[i].any({..._excluding, 'bool'}.contains) &&
          texts.indexed.any(
            (other) =>
                (other.$1 != i || names[i].contains('bool')) &&
                other.$2.any(
                  (rule) => rule
                      .split(RegExp('[:,]'))
                      .skip(1)
                      .any((to) => to.split('.').first == key.split('.').first),
                ),
          )) {
        return false;
      }
      // What is left out of a parent, and whether that opens the rest of it.
      if (names[i].any(_excluding.contains) &&
          (key.contains('.') ||
              keys.any((other) => other.startsWith('$key.')))) {
        return false;
      }
      final isNumber = names[i].any(_numbers.contains);
      // Laravel does not find the rules of a key with a dot when it writes the
      // size that the field was compared with.
      if (isNumber &&
          key.contains(r'\.') &&
          names[i].any(const {'gt', 'gte', 'lt', 'lte'}.contains)) {
        return false;
      }
      if (names[i].any(const {'array', 'list'}.contains) &&
          _meetsNothing(data, key, keys)) {
        return false;
      }
      for (final value in _at(data, key)) {
        if (!_isFair(texts[i], names[i], isNumber, value, data)) {
          return false;
        }
      }
    }
    return true;
  }

  /// Whether an element under [key] is met by none of the rules for what is
  /// below it. Laravel gives the whole of it then, Daravel none of its keys.
  static bool _meetsNothing(
    Map<String, Object?> data,
    String key,
    List<String> keys,
  ) {
    final below = [
      for (final other in keys)
        if (other.startsWith('$key.')) other.substring(key.length + 1),
    ];
    return below.isNotEmpty &&
        below.every((rest) => rest.split('.').contains('*')) &&
        _at(data, key).any(
          (value) =>
              _at(value, '*').isNotEmpty &&
              below.every(
                (rest) => _at(
                  value,
                  rest.substring(0, rest.lastIndexOf('*') + 1),
                ).isEmpty,
              ),
        );
  }

  static bool _isLooseBoolean(Object? value) =>
      value == 'true' || value == 'false' || value is double;

  bool _isFair(
    List<String> rules,
    Set<String> names,
    bool isNumber,
    Object? value,
    Map<String, Object?> data,
  ) {
    final sized = names.any(_sizes.contains);
    if (sized && !isNumber && (value is num || value is bool)) {
      return false;
    }
    if (sized && value is bool || sized && value == null) {
      return false;
    }
    // PHP reads `{}` as it reads `[]`, and here `list` takes only a list.
    if (value is Map && value.isEmpty && names.contains('list')) {
      return false;
    }
    final isWhole = value is List || value is Map;
    // Without `array`, the message speaks of what was sent.
    if (sized &&
        isWhole &&
        !names.contains('array') &&
        !names.contains('list')) {
      return false;
    }
    // Laravel makes a text of each value, and fails on a list.
    if (isWhole && rules.contains('distinct:ignore_case')) {
      return false;
    }
    // Laravel's message has the length of the other number as a text.
    if (!isNumber &&
        value is String &&
        num.tryParse(value.trim()) == null &&
        rules.any((rule) {
          final [name, ...parameter] = rule.split(':');
          return const {'gt', 'gte', 'lt', 'lte'}.contains(name) &&
              _at(data, parameter.first).any((other) => other is num);
        })) {
      return false;
    }
    // Laravel looks at a text alone, and takes everything else.
    if (names.contains('encoding') && value is! String) {
      return false;
    }
    final isAsked = names.contains('exists') || names.contains('unique');
    // Of a list, Laravel asks the database for whatever its first value is,
    // and for a field with a dot in its name also when another rule refused.
    if (isAsked && (isWhole || data.containsKey('a.b'))) {
      return false;
    }
    // Laravel writes `1.0` as `1` and looks for that. Daravel does so on MySQL,
    // and on PostgreSQL for a field of numbers.
    if (isAsked &&
        value is double &&
        value == value.roundToDouble() &&
        !(_isMySql || _isPostgres && isNumber)) {
      return false;
    }
    // MySQL reads a number in the text that begins with one.
    if (isAsked &&
        _isMySql &&
        value is String &&
        num.tryParse(value) == null &&
        RegExp(r'^\s*[-+.\d]').hasMatch(value)) {
      return false;
    }
    if (value is num &&
        names.any(
          const {
            'regex', 'not_regex', 'alpha_num', 'alpha_dash', 'json', //
            'encoding',
          }.contains,
        )) {
      return false;
    }
    if (value == true &&
        (names.contains('integer') ||
            names.contains('int') ||
            names.contains('json'))) {
      return false;
    }
    if (value is bool && rules.any((r) => r.startsWith('in:'))) {
      return false;
    }
    if (value is double &&
        value == value.roundToDouble() &&
        names.any(
          const {
            'digits', 'digits_between', 'min_digits', 'max_digits', //
            'decimal',
          }.contains,
        )) {
      return false;
    }
    // Dates: ISO 8601 alone, and what is no date is not compared.
    if (names.contains('date') && value != null && !_isIsoOrNoDate(value)) {
      return false;
    }
    if (names.any(_dated.contains)) {
      if (names.contains('date_format')) {
        return false;
      }
      if (!_isIso(value)) {
        return false;
      }
      for (final rule in rules) {
        final [name, ...parameter] = rule.split(':');
        if (_dated.contains(name) &&
            parameter.first.endsWith('_at') &&
            !_isIso(data[parameter.first])) {
          return false;
        }
      }
    }
    return true;
  }

  static final bool _isMySql = Platform.environment['DB_CONNECTION'] == 'mysql';
  static final bool _isPostgres =
      Platform.environment['DB_CONNECTION'] == 'pgsql';

  static final RegExp _iso = RegExp(r'^\d{4}-\d\d-\d\d');

  static bool _isIso(Object? value) =>
      value is String && _iso.hasMatch(value) && value != '2026-02-30';

  static bool _isIsoOrNoDate(Object? value) =>
      value is String &&
      (_iso.hasMatch(value) || const {'abc', '日本語', '😀'}.contains(value));

  static bool _any(Object? value, bool Function(Object?) test) =>
      switch (value) {
        final Map<Object?, Object?> map => map.values.any(
          (item) => _any(item, test),
        ),
        final List<Object?> list => list.any((item) => _any(item, test)),
        _ => test(value),
      };

  static List<Object?> _at(Object? data, String key) {
    var found = [data];
    for (final part
        in key
            .replaceAll(r'\.', '\u0000')
            .split('.')
            .map((part) => part.replaceAll('\u0000', '.'))) {
      found = [
        for (final value in found)
          if (value is Map)
            ...part == '*'
                ? value.values
                : [if (value.containsKey(part)) value[part]]
          else if (value is List && part == '*')
            ...value,
      ];
    }
    return found;
  }

  @override
  Future<Object?> answer(Case one) async {
    final rules = (one['rules']! as Map<String, Object?>)
        .cast<String, Object>();
    final data = one['data']! as Map<String, Object?>;
    final first = await _validator(rules, data);
    // By now the texts are known, and the same rules can have a plan.
    for (var i = 0; i < 2; i++) {
      final again = await _request(rules, data);
      if (!sameJson(again, first)) {
        return {'validator': first, 'request': again};
      }
    }
    return first;
  }

  Future<Object?> _validator(
    Map<String, Object> rules,
    Map<String, Object?> data,
  ) => _said(
    () => Validator(data, rules, container: Container.current).validate(),
  );

  Future<Object?> _request(
    Map<String, Object> rules,
    Map<String, Object?> data,
  ) => _said(
    () => Request.fake(method: 'POST', path: '/', json: data).validate(rules),
  );

  static Future<Object?> _said(Future<ValidatedData> Function() asked) async {
    try {
      final validated = await asked();
      return {'validated': asPhp(validated.toMap())};
    } on ValidationException catch (refused) {
      return refused.toJson();
    }
  }

  @override
  Iterable<Case> smaller(Case one) sync* {
    final rules = one['rules']! as Map<String, Object?>;
    final data = one['data']! as Map<String, Object?>;
    Case of(Map<String, Object?> rules, Map<String, Object?> data) => {
      'kind': 'validation',
      'rules': rules,
      'data': data,
    };
    for (final key in rules.keys) {
      yield of({...rules}..remove(key), data);
    }
    for (final less in smallerJson(data)) {
      yield of(rules, less! as Map<String, Object?>);
    }
    for (final MapEntry(:key, :value) in rules.entries) {
      final list = '$value'.split('|');
      for (var i = 0; list.length > 1 && i < list.length; i++) {
        yield of({
          ...rules,
          key: ([...list]..removeAt(i)).join('|'),
        }, data);
      }
    }
  }

  @override
  String? difference(Case one, Object? laravel, Object? daravel) {
    if (laravel is! Map || daravel is! Map) {
      return 'no answer';
    }
    if (daravel.containsKey('request')) {
      return 'the request and the Validator';
    }
    if (laravel.containsKey('throws') || daravel.containsKey('throws')) {
      return laravel.containsKey('throws') == daravel.containsKey('throws')
          ? null
          : 'throws';
    }
    if (laravel.containsKey('errors') != daravel.containsKey('errors')) {
      return laravel.containsKey('errors')
          ? 'Laravel refuses'
          : 'Daravel refuses';
    }
    if (!laravel.containsKey('errors')) {
      return _sameData(laravel['validated'], daravel['validated'])
          ? null
          : 'validated()';
    }
    final theirs = laravel['errors'], ours = daravel['errors'];
    if (!sameJson(theirs, asPhp(ours))) {
      return 'errors';
    }
    return '${(theirs as Map).keys}' != '${(ours as Map).keys}' ||
            laravel['message'] != daravel['message']
        ? 'the order of the errors'
        : null;
  }

  /// Where Laravel's list has holes, and is a map, Daravel's has nulls.
  static bool _sameData(Object? laravel, Object? daravel) {
    if (laravel is Map && daravel is List) {
      return [for (var i = 0; i < daravel.length; i++) i].every(
            (i) => laravel.containsKey('$i')
                ? _sameData(laravel['$i'], daravel[i])
                : daravel[i] == null,
          ) &&
          laravel.keys.every(
            // `01` is a key of its own to PHP.
            (key) => switch (int.tryParse('$key')) {
              final i? => '$i' == '$key' && i >= 0 && i < daravel.length,
              _ => false,
            },
          );
    }
    if (laravel is Map && daravel is Map) {
      return laravel.length == daravel.length &&
          laravel.keys.every(
            (key) =>
                daravel.containsKey(key) &&
                _sameData(laravel[key], daravel[key]),
          );
    }
    if (laravel is List && daravel is List) {
      return laravel.length == daravel.length &&
          [for (var i = 0; i < laravel.length; i++) i]
              .every((i) => _sameData(laravel[i], daravel[i]));
    }
    return sameJson(laravel, daravel);
  }

  @override
  String family(Case one) => [
    for (final text in (one['rules']! as Map<String, Object?>).values)
      ('$text'.split('|').map((rule) => rule.split(':').first).toList()..sort())
          .join('|'),
  ].join(' + ');
}

/// [value] with one part less, or a simpler one.
Iterable<Object?> smallerJson(Object? value) sync* {
  switch (value) {
    case final Map<String, Object?> map:
      for (final key in map.keys) {
        yield {...map}..remove(key);
      }
      for (final MapEntry(:key, :value) in map.entries) {
        for (final less in smallerJson(value)) {
          yield {...map, key: less};
        }
      }
    case final List<Object?> list:
      for (var i = 0; i < list.length; i++) {
        yield [...list]..removeAt(i);
      }
      for (final (i, item) in list.indexed) {
        for (final less in smallerJson(item)) {
          yield [...list]..[i] = less;
        }
      }
    case final String text when text.length > 1:
      yield 'a';
      yield '1';
    case final num number when number != 1:
      yield 1;
  }
}
