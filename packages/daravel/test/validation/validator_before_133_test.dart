import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/validator_before_133.dart' as before;

/// The validator answers as it did before 1.33 made it cheaper: for every
/// generated set of rules and input, today's and the copy of the old one
/// (`support/validator_before_133.dart`) give the same errors in the same
/// order with the same messages, the same `failed()` and `validated()`, show
/// their rules the same, change the input the same, and throw the same.
///
/// Each case is built twice from its seed, once for each validator, so the
/// two share no input, no rule and no state. The rule classes and the
/// messages are today's on both sides; what the validator itself does with
/// them is compared. (`input_path_differential_test.dart` compares with an
/// older copy that has its own rules as well.)
///
/// `DARAVEL_BEFORE_133_CASES` runs more cases than the usual, and
/// `DARAVEL_BEFORE_133_FIRST` starts at another one.
void main() {
  int setting(String name, int otherwise) =>
      int.parse(Platform.environment[name] ?? '$otherwise');
  final first = setting('DARAVEL_BEFORE_133_FIRST', 0);
  final cases = setting('DARAVEL_BEFORE_133_CASES', 9600);
  const chunks = 8;

  final seen = <String, int>{};
  for (var chunk = 0; chunk < chunks; chunk++) {
    test('as before 1.33, part ${chunk + 1} of $chunks', () async {
      for (var seed = first + chunk; seed < first + cases; seed += chunks) {
        final was = await _outcome(_Case(seed), _before);
        final now = await _outcome(_Case(seed), _now);
        if (was.join('\n') != now.join('\n')) {
          fail('Case $seed\n${_Case(seed)}\n${_firstDifference(was, now)}');
        }
        for (final what in _features(was)) {
          seen[what] = (seen[what] ?? 0) + 1;
        }
      }
    });
  }

  test('two requests at once do not see each other', () async {
    for (var seed = first; seed < first + 600; seed += 3) {
      final seeds = [seed, seed + 1, seed + 2];
      final alone = [
        for (final seed in seeds) await _outcome(_Case(seed), _now),
      ];
      final together = await Future.wait([
        for (final seed in seeds) _outcome(_Case(seed), _now),
      ]);
      expect(together, alone, reason: 'cases $seeds');
    }
  });

  test('an object of the application is a value like any other', () async {
    const data = {
      'a': Object(),
      'items': [Object()],
    };
    final validator = Validator(data, {'a': 'required', 'items.*': 'required'});
    expect((await validator.validate()).toMap(), data);
  });

  test('what is below a map without a key type is not written to', () async {
    Map<String, Object?> data() => {
      'items': <Object?>[
        <Object?, Object?>{
          'tags': List<Object?>.unmodifiable(['a']),
        },
      ],
    };
    const rules = {'items': 'required', 'items.*.tags.*': 'required'};
    final was = before.Validator(data(), rules);
    expect((await was.validate()).toMap(), data());
    final now = Validator(data(), rules);
    expect((await now.validate()).toMap(), data());
  });

  test('stopOnFirstFailure is asked after an attribute, not in front of the '
      'first: an error of a callback leaves the first one validated', () async {
    Map<String, Object> rules(
      Rule Function(void Function() callback) callback,
      void Function() addError,
    ) => {
      'a': [Rules.string(), callback(addError)],
      'b': 'string',
    };
    final callbacks = <String, Rule Function(void Function())>{
      'forEach': (addError) => Rules.forEach((_) {
        addError();
        return const [];
      }),
      'whenInput': (addError) => Rules.whenInput((_) {
        addError();
        return true;
      }, const []),
      'unlessInput': (addError) => Rules.unlessInput((_) {
        addError();
        return true;
      }, const []),
    };
    const data = {'a': 1, 'b': 1};
    const errors = {
      'x': ['bad'],
      'a': ['The a field must be a string.'],
    };
    const failed = {
      'a': ['string'],
    };
    for (final MapEntry(key: name, value: callback) in callbacks.entries) {
      late final before.Validator was;
      was = before.Validator(
        data,
        rules(callback, () => was.addError('x', 'bad')),
        stopOnFirstFailure: true,
      );
      expect(await was.run(), errors, reason: '$name before');
      expect(was.failed(), failed, reason: '$name before');
      late final Validator now;
      now = Validator(
        data,
        rules(callback, () => now.addError('x', 'bad')),
        stopOnFirstFailure: true,
      );
      expect(await now.run(), errors, reason: name);
      expect(now.failed(), failed, reason: name);
    }
  });

  test('more rule keys than are kept answer the same, also again', () async {
    final data = {
      for (var i = 0; i < 1200; i++) 'k$i': i.isEven ? {'id': i} : null,
    };
    final rules = {
      for (var i = 0; i < 1200; i++) 'k$i.${i % 3 == 0 ? '*' : 'id'}': 'string',
    };
    final was = await before.Validator(data, rules).run();
    expect(was, hasLength(600));
    for (var i = 0; i < 2; i++) {
      expect(await Validator(data, rules).run(), was);
    }
  });

  test('a string is as long as its runes', () {
    final random = Random(133);
    const units = [0x61, 0xE9, 0x4E2D, 0xD83D, 0xDE00, 0xDBFF, 0xDFFF, 0xE000];
    for (var i = 0; i < 5000; i++) {
      final text = String.fromCharCodes([
        for (var n = random.nextInt(8); n > 0; n--)
          units[random.nextInt(units.length)],
      ]);
      expect(sizeOf(text), text.runes.length, reason: '${text.codeUnits}');
    }
  });

  // Without this the parts above could pass on cases that show nothing.
  test('the cases reach what the validator can do', () {
    expect(seen.keys, containsAll(_marks.keys));
    for (final MapEntry(:key, :value) in seen.entries) {
      expect(value, greaterThan(cases ~/ 400), reason: '$key in $seen');
    }
  }, skip: cases < 8000 ? 'only a few cases ran' : false);
}

/// What a line of an outcome shows to have happened.
final Map<String, Pattern> _marks = {
  'an error': RegExp(r'^(run|validate): M\{.*: L\['),
  'no error': RegExp(r'^run: M\{\}$'),
  'an error below a list': RegExp(r'^run: .*items\.\d+\.\w+: L\['),
  'validated something': RegExp(r'^validated: .*M\{.+\}'),
  'validated a new map in a list': RegExp(r'^validated: .*L\[.*M\{'),
  'a gap in a validated list': RegExp(r'^validated: .*L\[null, '),
  'a run that threw': RegExp(r'^(run|validate): threw (?!Validation)'),
  'a ValidationException': RegExp(r'^validate: threw ValidationException'),
  'a rule that waited': RegExp(r'^shown: later'),
  'a hook': RegExp(r'^hook'),
  'an input changed by a rule': RegExp(r'^shown: changes'),
  'boolean attributes': RegExp(r'^shown: .*booleans \{\S'),
  'two runs at once': RegExp(r'^at once'),
  'a change while it runs': RegExp(r'^changed at once'),
  'an error added by a callback': RegExp(r'^adds: '),
  'an answer as a request gets it': RegExp(r'^answer: '),
  'a rule that asks the database': RegExp(r'^asked: '),
  'a map of numbers and texts as keys': RegExp(r'^input: .*N#\d+\{.*\('),
};

Iterable<String> _features(List<String> outcome) => [
  for (final MapEntry(:key, :value) in _marks.entries)
    if (outcome.any((line) => line.contains(value))) key,
];

String _firstDifference(List<String> was, List<String> now) {
  for (var i = 0; i < max(was.length, now.length); i++) {
    final a = i < was.length ? was[i] : '(nothing)';
    final b = i < now.length ? now[i] : '(nothing)';
    if (a != b) {
      return 'before: $a\nnow:    $b';
    }
  }
  return 'no difference';
}

/// A validator, today's or the one before, as the comparison uses it.
typedef _Subject = ({
  Future<Map<String, List<String>>> Function() run,
  Future<ValidatedData> Function() validate,
  Future<ValidatedData> Function() answer,
  List<String> Function(Object? data, String pattern) expand,
  ValidatedData Function() validated,
  Map<String, List<String>> Function() errors,
  Map<String, List<String>> Function() failed,
  Map<String, List<Rule>> rules,
  void Function(String attribute, String message) addError,
  void Function(FutureOr<void> Function() hook) after,
});

_Subject _now(_Case c) {
  final v = Validator(
    locale: c.locale,
    c.data,
    c.rules,
    messages: c.messages,
    attributes: c.attributes,
    stopOnFirstFailure: c.stopOnFirstFailure,
  );
  c.addError = v.addError;
  return (
    run: v.run,
    validate: v.validate,
    // How Request.validate and FormRequest ask, which `validate` answered.
    answer: () async => v.validateNow(),
    expand: Validator.expandPattern,
    validated: v.validated,
    errors: () => v.errors,
    failed: v.failed,
    rules: v.rules,
    addError: v.addError,
    after: (hook) => v.after((_) => hook()),
  );
}

_Subject _before(_Case c) {
  final v = before.Validator(
    locale: c.locale,
    c.data,
    c.rules,
    messages: c.messages,
    attributes: c.attributes,
    stopOnFirstFailure: c.stopOnFirstFailure,
  );
  c.addError = v.addError;
  return (
    run: v.run,
    validate: v.validate,
    answer: v.validate,
    expand: before.Validator.expandPattern,
    validated: v.validated,
    errors: () => v.errors,
    failed: v.failed,
    rules: v.rules,
    addError: v.addError,
    after: (hook) => v.after((_) => hook()),
  );
}

/// Everything an application can see of [c] on one validator, as lines.
Future<List<String>> _outcome(_Case c, _Subject Function(_Case) make) async {
  final out = c.log;
  final number = _numbered(c.data);
  String show(Object? value) => _show(value, number);
  Future<void> step(String name, FutureOr<Object?> Function() what) async {
    try {
      final value = await what();
      out.add('$name: ${show(value)}');
    } on ValidationException catch (error) {
      out.add('$name: threw ValidationException $error ${show(error.errors)}');
    } on Object catch (error) {
      out.add('$name: threw ${error.runtimeType} $error');
    }
  }

  final _Subject subject;
  try {
    subject = make(c);
  } on Object catch (error) {
    return out..add('made: threw ${error.runtimeType} $error');
  }
  final random = Random(c.seed ^ 0x5EED);
  if (random.nextInt(6) == 0) {
    await step('validated before', subject.validated);
    await step('errors before', subject.errors);
  }
  // The caller's map and lists are its own: a change after the validator
  // was made is not seen, one of the validator's own rules is.
  if (random.nextInt(8) == 0) {
    c.rules['late'] = 'required';
    if (c.rules['a'] case final List<Object> list) {
      list.clear();
    }
  }
  if (random.nextInt(8) == 0) {
    subject.rules['added'] = [Rules.required()];
    subject.rules['a']?.insert(0, Rules.filled());
  }
  if (random.nextInt(4) == 0) {
    final adds = random.nextBool();
    final waits = random.nextBool();
    final throws = random.nextInt(6) == 0;
    subject.after(() {
      out.add('hook: ${show(subject.errors())} ${show(subject.failed())}');
      if (adds) {
        subject.addError('hooked', 'by the hook');
      }
      if (throws) {
        final error = StateError('by the hook');
        return waits ? Future<void>.error(error) : throw error;
      }
      return waits ? Future<void>.delayed(Duration.zero) : null;
    });
  }
  Future<void> after() async {
    await step('errors', subject.errors);
    await step('failed', subject.failed);
    await step('validated', subject.validated);
    await step('validated again', subject.validated);
  }

  switch (random.nextInt(9)) {
    case 8:
      // The caller goes on while the validation waits, or before its answer
      // is asked for: a change of the input or of the rules in between.
      out.add('changed at once');
      final answer = random.nextBool() ? subject.validate() : subject.run();
      try {
        c.data['a'] = {'b': 'changed'};
        c.data.remove('b');
        if (c.data['items'] case final List<Object?> items) {
          items.add({'id': 'added'});
        }
      } on UnsupportedError {
        // An input that cannot be changed stays as it is.
      } on TypeError {
        // So does a list of numbers.
      }
      subject.rules['items.*']?.add(Rules.string());
      subject.rules['c']?.insert(0, Rules.nullable());
      subject.rules['later'] = [Rules.required()];
      await step('validate', () => answer);
      await after();
    case 0 || 1 || 2:
      await step('run', subject.run);
      await after();
      await step('validate', subject.validate);
      await after();
    case 3:
      out.add('at once');
      await Future.wait([
        step('run', subject.run),
        random.nextBool()
            ? step('run', subject.run)
            : step('validate', subject.validate),
      ]);
      await after();
    case 4 || 5:
      await step('answer', subject.answer);
      await after();
      await step('answer', subject.answer);
    default:
      await step('validate', subject.validate);
      await after();
      await step('run', subject.run);
      await after();
  }
  out.add(
    'rules: ${{
      for (final MapEntry(:key, :value) in subject.rules.entries) key: [for (final rule in value) '${rule.name} ${rule.implicit}'],
    }}',
  );
  for (final pattern in c.patterns) {
    await step('expand $pattern', () => subject.expand(c.data, pattern));
  }
  await step('input', () => c.data);
  return out;
}

/// The maps and lists of [data], each with a number, so that a value of the
/// input which is handed out is told from a copy of it.
Map<Object, int> _numbered(Object? data) {
  final numbers = Map<Object, int>.identity();
  void visit(Object? value) {
    if (value is Map<Object?, Object?> || value is List<Object?>) {
      numbers[value!] = numbers.length;
      (value is Map<Object?, Object?> ? value.values : value as List<Object?>)
          .forEach(visit);
    }
  }

  visit(data);
  return numbers;
}

String _show(Object? value, Map<Object, int> numbers) {
  final number = value == null ? null : numbers[value];
  final mark = number == null ? '' : '#$number';
  return switch (value) {
    Map<Object?, Object?>() =>
      '${value is Map<String, Object?> ? 'M' : 'N'}$mark{${[for (final MapEntry(:key, :value) in value.entries) '${key is String ? key : '($key)'}: ${_show(value, numbers)}'].join(', ')}}',
    List<Object?>() =>
      'L$mark[${[for (final item in value) _show(item, numbers)].join(', ')}]',
    String() => "'$value'",
    _ => '$value',
  };
}

/// A set of rules and an input, the same for the same [seed].
final class _Case {
  _Case(this.seed) : _random = Random(seed) {
    // Half of the cases are of the usual kind: plain keys, texts of rules.
    _usual = _random.nextBool();
    for (final key in _some(_usual ? _plain : _keys, 7)) {
      if (_random.nextInt(4) > 0 || !key.contains('*')) {
        final top = key.split('.').first;
        if (top != '*' && _random.nextInt(5) > 0) {
          data.putIfAbsent(top, () => _value(top, 0));
        }
      }
      rules[key] = _rulesFor();
    }
    for (final key in _some(_topLevel, 3)) {
      data.putIfAbsent(key, () => _value(key, 0));
    }
    if (_random.nextInt(3) == 0) {
      messages = {
        for (final key in _some(_messageKeys, 3)) key: 'Own $key of :attribute',
      };
    }
    if (_random.nextInt(4) == 0) {
      attributes = {
        for (final key in _some([..._keys, 'items.0.id'], 3)) key: 'the <$key>',
      };
    }
    stopOnFirstFailure = _random.nextInt(8) == 0;
    locale = _random.nextInt(5) == 0 ? 'id' : 'en';
    patterns = _some(_keys, 2);
    if (_random.nextInt(12) == 0) {
      data = Map.unmodifiable(data);
    }
  }

  final int seed;
  final Random _random;
  late final bool _usual;

  /// What the rules were shown, and what the validator answered.
  final List<String> log = [];
  Map<String, Object?> data = {};
  final Map<String, Object> rules = {};
  Map<String, String> messages = const {};
  Map<String, String> attributes = const {};
  bool stopOnFirstFailure = false;
  late final String locale;
  late final List<String> patterns;

  /// `addError` of the validator the case is given to: a callback or a rule
  /// of an application can hold it.
  late void Function(String attribute, String message) addError;

  static const _plain = ['a', 'b', 'c', 'name', 'age', 'flag', 'tags', 'user'];
  static const _topLevel = [..._plain, 'items', '', 'a.b', '0', '*', 'x'];
  static const _keys = [
    'a', 'b', 'c', 'flag', 'user', 'user.name', 'user.meta.b', 'user.*', //
    'tags', 'tags.*', 'tags.0', 'tags.01', 'items', 'items.*', 'items.*.id',
    'items.*.b', 'items.*.meta', 'items.*.meta.b', 'items.*.meta.*',
    'items.1.id', 'items.*.*', 'items.*.tags.*', '*', '*.id', '*.*', '', '0',
    'a.b', '.b', 'x.y.z', 'flag.*', 'user.*.b', 'items.3',
  ];
  static const _messageKeys = [
    'required', 'a.required', 'items.*.id.required', 'items.0.id.integer', //
    'integer', 'min', 'min.string', 'b.string', 'tags.*.string', 'custom',
  ];
  static const _texts = [
    'required', 'nullable', 'sometimes', 'bail', 'filled', 'present', //
    'string', 'integer', 'numeric', 'boolean', 'boolean:strict', 'array',
    'list', 'map', 'min:2', 'max:3', 'between:1,3', 'size:2', 'in:x,yes,1',
    'not_in:x,2', 'alpha', 'prohibited', 'missing', 'accepted', 'distinct',
    'confirmed', 'exclude', 'gt:b', 'lte:items.*.b', 'same:b',
    'different:a', 'required_if:flag,true', 'required_if:items.*.b,x',
    'required_with:a', 'required_with:items.*.id', 'required_without:b',
    'required_unless:a,x', 'exclude_if:a,x', 'exclude_if:items.*.b,x',
    'exclude_unless:flag,1', 'exclude_with:b', 'exclude_without:b',
    'in_array:tags.*', 'in_array:items.*.b', 'prohibits:b', 'digits:1',
    'missing_if:a,x', 'present_with:b', 'array:id,b', 'email', 'date',
  ];

  bool _one(int of) => _random.nextInt(of) == 0;
  T _pick<T>(List<T> from) => from[_random.nextInt(from.length)];
  List<T> _some<T>(List<T> from, int most) =>
      {for (var i = _random.nextInt(most + 1); i > 0; i--) _pick(from)}
          .toList();

  Object? _value(String key, int depth) {
    if (depth < 3 &&
        (const {'items', 'tags', 'user', 'meta'}.contains(key)
            ? !_one(6)
            : _one(6))) {
      return _container(key, depth);
    }
    return _pick<Object?>(const [
      null, '', '  ', 'x', 'yes', 'no', 'true', '1', '2', 'abc', 'Üñí😀', //
      0, 1, 2, 3, 1.5, true, false, 'a@example.com', '2026-12-23',
      <String, Object?>{}, <Object?>[],
    ]);
  }

  Object _container(String key, int depth) {
    final length = _random.nextInt(4);
    if (key == 'tags' || key == 'items' ? !_one(6) : _one(4)) {
      final list = <Object?>[
        for (var i = 0; i < length; i++)
          _value(key == 'items' ? 'meta' : 'leaf', depth + 1),
      ];
      return switch (_random.nextInt(18)) {
        0 || 1 || 2 => List<Object?>.unmodifiable(list),
        3 => List<Object?>.of(list, growable: false),
        4 => <int>[for (var i = 0; i < length; i++) i],
        _ => list,
      };
    }
    const keys = ['id', 'b', 'meta', 'tags', 'name', 'x.y', '0', '1', '*', ''];
    final inner = _some(keys, 5);
    if (_one(6)) {
      return <Object?, Object?>{
        for (final key in inner) key: _value(key, depth + 1),
        if (_one(3)) 7: _value('leaf', depth + 1),
        // Written as `0` and `null`, the first as a key above is.
        if (_one(4)) 0: _value('meta', depth + 1),
        if (_one(6)) null: _value('leaf', depth + 1),
      };
    }
    if (_one(12)) {
      return <String, int>{for (final key in inner) key: _random.nextInt(4)};
    }
    final map = <String, Object?>{
      for (final key in inner) key: _value(key, depth + 1),
    };
    return _one(6) ? Map<String, Object?>.unmodifiable(map) : map;
  }

  Object _rulesFor() {
    final texts = [for (var i = _random.nextInt(4); i >= 0; i--) _pick(_texts)];
    if (_usual && !_one(8)) {
      return _one(200) ? '${texts.join('|')}|no_such_rule' : texts.join('|');
    }
    return <Object>[
      for (final text in texts) _one(2) ? text : _object(0),
      if (_one(2)) _shown('shown'),
    ];
  }

  List<Rule> _objects(int depth) => [
    for (var i = _random.nextInt(3); i > 0; i--)
      _one(2) ? _object(depth) : RuleParser.parse(_pick(_texts)).single,
  ];

  Rule _object(int depth) {
    final kind = _random.nextInt(depth > 2 ? 6 : 13);
    switch (kind) {
      case 0 || 1:
        return _shown('shown');
      case 2:
        final fails = _one(2);
        final show = _shown('later').check;
        return ClosureRule((c) async {
          await null;
          await show(c);
          return fails ? 'number late' : null;
        });
      case 3:
        return Rules.custom((c) => c.value == 'x' ? 'is x' : null);
      case 4:
        if (_one(3)) {
          // Not asked once another rule of the attribute has failed.
          final name = _one(2) ? 'unique' : 'exists';
          final late = _one(2);
          return ClosureRule(name: name, (c) {
            log.add('asked: $name ${c.attribute}');
            return late ? Future.value(name) : name;
          });
        }
        return _one(3)
            ? Rules.custom((c) => throw StateError('rule on ${c.attribute}'))
            : Rules.custom((c) => Future<String?>.value('was late'));
      case 5:
        final to = _value('meta', 1);
        return _one(3)
            ? Rules.custom((c) {
                log.add('shown: changes ${c.attribute}');
                try {
                  data['b'] = to;
                  data.remove('c');
                } on UnsupportedError {
                  // An input that cannot be changed stays as it is.
                }
                return null;
              })
            : _shown('shown');
      case 6 || 7:
        final rules = _objects(depth + 1);
        final otherwise = _objects(depth + 1);
        final key = _pick(_topLevel);
        final aside = _aside();
        return _one(2)
            ? Rules.whenInput(
                (input) {
                  aside('when');
                  return input.containsKey(key);
                },
                rules,
                otherwise: otherwise,
              )
            : Rules.unlessInput(
                (input) {
                  aside('unless');
                  return input[key] == null;
                },
                rules,
                otherwise: otherwise,
              );
      case 8 || 9:
        final rules = _objects(depth + 1);
        final aside = _aside();
        return Rules.forEach((item) {
          log.add('each: ${item.attribute} ${item.value} ${item.parent}');
          aside('each');
          return rules;
        });
      case 10 || 11:
        final rules = {
          for (final key in _some(const ['b', 'id', 'meta.b', '*', 'x.y'], 2))
            key: _objects(depth + 1),
        };
        final aside = _aside();
        return Rules.forEachNested((_) {
          aside('nested');
          return rules;
        });
      default:
        return Rules.anyOf([_objects(depth + 1), _objects(depth + 1)]);
    }
  }

  /// What a callback does besides its answer: now and then it adds an error.
  void Function(String) _aside() {
    if (!_one(5)) {
      return (_) {};
    }
    final to = _pick(const ['a', 'items.0', 'added']);
    return (who) {
      log.add('adds: $to by $who');
      addError(to, 'added by $who');
    };
  }

  /// A rule that writes down all it is shown.
  ClosureRule _shown(String how) {
    final fails = _one(4);
    return ClosureRule((c) {
      log.add(
        'shown: $how ${c.attribute} of ${c.pattern} is ${c.value} '
        '${c.present} ${c.numeric} booleans ${c.booleans} in ${c.data} '
        '"${c.displayName(c.attribute)}" ${c.root('items.*.b')} '
        '${c.sibling('b')} ${c.locale}',
      );
      return fails ? 'was $how' : null;
    });
  }

  @override
  String toString() =>
      'data: $data\nrules: ${{
        for (final MapEntry(:key, :value) in rules.entries) key: value is List<Object?> ? [for (final rule in value) rule is Rule ? '<${rule.name}>' : rule] : value,
      }}\n'
      'messages: $messages\nattributes: $attributes\n'
      'stopOnFirstFailure: $stopOnFirstFailure';
}
