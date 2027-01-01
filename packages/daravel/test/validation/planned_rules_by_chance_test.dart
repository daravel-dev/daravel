import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/by_chance.dart';

/// The rules of a form request go by a plan that is made once. Here they are
/// asked beside [Validator], which reads them anew each time: the same data
/// passes, as the same types, and the rest gets the same errors in the same
/// order.
void main() {
  late Application app;

  setUpAll(() async {
    app = Application.configure().withEnv(const {
      'APP_ENV': 'testing',
      'DB_DATABASE': ':memory:',
      'LOG_CHANNEL': 'null',
    }).create();
    await app.boot();
    await app.run(() async {
      await DB.statement(
        'CREATE TABLE odd (id INTEGER PRIMARY KEY, t TEXT, i INTEGER, v, '
        'a TEXT COLLATE NOCASE)',
      );
      // What a column holds need not be of its type in SQLite.
      final r = Random(5);
      final cells = [
        for (final value in _values)
          if (value is String || value is num || value == null) value,
      ];
      for (var id = 1; id <= 20; id++) {
        await DB.statement('INSERT INTO odd VALUES (?, ?, ?, ?, ?)', [
          id, for (var j = 0; j < 4; j++) oneOf(r, cells), //
        ]);
      }
    });
  });

  tearDownAll(() => app.shutdown());

  byChance(
    'a form request says what the Validator says',
    120,
    (r) => app.run(() => _rules(r)),
  );
}

final class _Form extends FormRequest<ValidatedData> {
  _Form(this._rules, this._messages, this._attributes);

  final Map<String, Object> _rules;
  final Map<String, String> _messages, _attributes;

  @override
  Map<String, Object> rules(Request request) => _rules;

  @override
  Map<String, String> messages() => _messages;

  @override
  Map<String, String> attributes() => _attributes;
}

const List<Object?> _values = [
  null, '', ' ', 'a', 'A', 'b', ' a ', '1', '01', '1.0', '2', '2.50', '10', //
  0, 1, 2, 3, -1, 2.0, 2.5, -0.0, true, false, 'true', 'on', '-5', 'aB', 'é',
  9007199254740993, '9007199254740993', "o'x", '2026-01-02', '[1]', '1e1',
  'a@b.co', 'a@b', 'http://a.b', '127.0.0.1', '#fff',
  <Object?>[],
  [1, 2],
  ['a', 'a'],
  [null],
  [
    [1],
  ],
  <String, Object?>{}, {'a': 1}, {'x': 'a', 'y': null},
];

/// Those that nearly every rule says something of.
const List<Object?> _common = [null, '', 'a', '1', '10', 1, 3, 10];

String _number(Random r) => oneOf(r, ['0', '1', '2', '3', '5', '2.5', '10']);

String _word(Random r) =>
    oneOf(r, ['a', 'b', '1', '01', 'true', '', ' ', '"a,b"', 'null', '2.50']);

/// How a field begins, and what comes together in the rules of one: a type and a
/// size that is counted by it, two that ask the database, or anything.
String _field(Random r) => [
  ?oneOf(r, [null, null, 'required', 'nullable', 'sometimes', 'bail']),
  ...switch (r.nextInt(3)) {
    0 => [
      oneOf(r, ['integer', 'numeric', 'string', 'array']),
      oneOf(r, ['min:2', 'max:2', 'max:3', 'max:2.5', 'size:2']),
    ],
    1 => [
      'exists:odd,${_column(r)}',
      'unique:odd,${_column(r)}',
    ]..length = 1 + r.nextInt(2),
    _ => [for (var i = r.nextInt(3); i > 0; i--) _rule(r)],
  },
].join('|');

String _column(Random r) => oneOf(r, ['t', 'i', 'v', 'a']);

String _rule(Random r) => switch (r.nextInt(28)) {
  0 => 'required',
  1 || 2 || 3 => 'min:0',
  4 || 5 => 'max:10',
  6 => 'string',
  7 => oneOf(r, ['integer', 'integer:strict']),
  8 => oneOf(r, ['numeric', 'decimal:${_number(r)}']),
  9 => oneOf(r, ['boolean', 'boolean:strict', 'accepted']),
  10 => oneOf(r, ['array', 'array:a,x', 'list', 'map']),
  11 => oneOf(r, ['email', 'email:filter', 'url', 'ip', 'date']),
  12 => 'min:${_number(r)}',
  13 => 'max:${_number(r)}',
  14 => 'between:${_number(r)},${_number(r)}',
  15 => 'size:${_number(r)}',
  16 => 'in:${_word(r)},${_word(r)}',
  17 => 'not_in:${_word(r)},${_word(r)}',
  18 => '${oneOf(r, ['gt', 'lte', 'same', 'different'])}:b',
  19 => oneOf(r, ['required_with:b', 'required_if:b,${_word(r)}']),
  20 => oneOf(r, ['confirmed', 'prohibited', 'missing', 'present']),
  21 || 22 || 23 || 24 => 'exists:odd,${_column(r)}',
  _ =>
    'unique:odd,${_column(r)}'
        '${r.nextBool() ? '' : ',${oneOf(r, ['1', '2', 'NULL', '"3"'])}'}',
};

/// [value] with the type of each part of it.
String _typed(Object? value) => switch (value) {
  final Map<Object?, Object?> map =>
    '{${[for (final e in map.entries) '${e.key}: ${_typed(e.value)}'].join(', ')}}',
  final List<Object?> list => '[${list.map(_typed).join(', ')}]',
  final String text => jsonEncode(text),
  _ => '${value.runtimeType} $value',
};

Future<String> _outcome(Future<ValidatedData> Function() validate) async {
  try {
    return 'passes ${_typed((await validate()).toMap())}';
  } on ValidationException catch (error) {
    return 'fails ${_typed(error.errors)} ${error.message}';
  } on Object catch (error) {
    return 'throws ${error.runtimeType} ${'$error'.split('\n').first}';
  }
}

Future<void> _rules(Random r) async {
  final fields = oneOf(r, [
    ['a'],
    ['a'],
    ['a', 'b'],
    ['a', 'b', 'c'],
    ['a', 'b', 'a_confirmation'],
    ['c', 'c.*', 'b'],
    ['a', 'a.x', 'b'],
  ]);
  final rules = <String, Object>{
    for (final field in [...fields]..shuffle(r))
      if (r.nextInt(5) > 0) field: _field(r),
  };
  final messages = {
    if (r.nextInt(4) == 0) '${oneOf(r, fields)}.required': 'own :attribute',
    if (r.nextInt(4) == 0) 'max': 'any :attribute of :input over :max',
  };
  final attributes = {if (r.nextInt(4) == 0) oneOf(r, fields): 'the name'};
  // The same plan for each of them.
  for (var i = 0; i < 4; i++) {
    final input = {
      for (final field in ['a', 'b', 'c', 'a_confirmation'])
        if (r.nextInt(8) > 0)
          field: oneOf(r, r.nextInt(3) > 0 ? _common : _values),
    };
    Request request() => Request.fake(method: 'POST', json: input);
    final read = await request().all();
    expect(
      await _outcome(
        () => FormRequest.run(_Form(rules, messages, attributes), request()),
      ),
      await _outcome(
        () => Validator(
          read,
          rules,
          messages: messages,
          attributes: attributes,
          container: Container.current,
        ).validate(),
      ),
      reason: '$rules of ${jsonEncode(input)}',
    );
  }
}
