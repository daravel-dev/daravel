import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/rule_plan.dart';
import 'package:test/test.dart';

/// While `exists` or `unique` waits for the database, another part of the
/// application may change the input. What was checked is what is given back,
/// and what the errors speak of.
final class _Gated implements DatabaseDriver {
  /// The queries, each with the call that answers it.
  final List<(List<Object?>, void Function(int count))> asked = [];

  @override
  SqlDialect get dialect => .sqlite;
  @override
  String get name => 'gated';
  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) {
    final answer = Completer<List<Map<String, Object?>>>();
    asked.add((
      bindings,
      (count) => answer.complete([
        {'aggregate': count},
      ]),
    ));
    return answer.future;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Gives the validation a map that the application still holds.
final class _Form extends FormRequest {
  const _Form(this.input, this.texts);

  final Map<String, Object?> input;
  final Map<String, Object> texts;

  @override
  Map<String, Object> rules(Request request) => texts;
  @override
  Map<String, Object?> prepare(Request request, Map<String, Object?> _) =>
      input;
  @override
  Map<String, String> messages() => _messages;
}

const _messages = {'exists': 'No such :attribute'};

void main() {
  late _Gated driver;
  late DatabaseManager db;
  late Container container;

  setUp(() {
    driver = _Gated();
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(driver: 'sqlite', database: 'none'),
        },
      ),
      drivers: {'sqlite': (_, _) => driver},
    );
    container = Container()..instance<DatabaseManager>(db);
  });
  tearDown(() => db.closeAll());

  Request post(Map<String, Object?> json) => Request.fake(
    method: 'POST',
    path: '/',
    body: jsonEncode(json),
    headers: {'content-type': 'application/json'},
  );

  /// Validates until the texts of [rules] are known.
  Future<void> known(Map<String, Object> rules) async {
    for (var i = 0; i < 2; i++) {
      try {
        await Request.fake().validate(rules);
      } on ValidationException {
        // Only the texts count.
      }
    }
    expect(RulePlan.of(rules), isNotNull);
  }

  /// What [validate] gives, or the errors it throws. Before each query is
  /// answered, by the [counts] in turn, [change] is called.
  Future<Object> outcome(
    Future<ValidatedData> Function() validate,
    List<int> counts,
    FutureOr<void> Function() change,
  ) => container.runScoped('request', (_) async {
    Object? answer;
    final done = validate().then<void>(
      (data) => answer = data.toMap(),
      onError: (Object error) =>
          answer = error is ValidationException ? error.errors : error,
    );
    for (final (i, count) in counts.indexed) {
      while (driver.asked.length <= i) {
        await pumpEventQueue(times: 1);
      }
      await change();
      driver.asked[i].$2(count);
    }
    await done;
    return answer!;
  });

  const two = {
    'id': 'required|exists:users,id',
    'team': 'required|exists:teams,id',
  };

  test('the errors are of the value that was refused', () async {
    await known(two);
    final request = post({'id': 9, 'team': 2});
    expect(
      await outcome(() => request.validate(two, messages: _messages), [
        0,
        1,
      ], () => request.merge({'id': 1})),
      {
        'id': ['No such id'],
      },
    );
  });

  test('a value changed in the map of body() is not let through', () async {
    await known(two);
    final request = post({'id': 1, 'team': 9});
    expect(
      await outcome(
        () => request.validate(two, messages: _messages),
        [1, 0],
        () async => (await request.body() as Map<String, Object?>)
          ..['id'] = 5
          ..['team'] = 2,
      ),
      {
        'team': ['No such team'],
      },
    );
    expect(
      [for (final (bound, _) in driver.asked) bound],
      [
        [1],
        [9],
      ],
    );
  });

  test('nor one in the map of a form request', () async {
    await known(two);
    for (final (counts, expected) in [
      (
        [1, 0],
        {
          'team': ['No such team'],
        },
      ),
      ([1, 1], {'id': 1, 'team': 9}),
    ]) {
      driver.asked.clear();
      final input = <String, Object?>{'id': 1, 'team': 9};
      expect(
        await outcome(
          () => _Form(input, two).validateRequest(Request.fake()),
          counts,
          () => input
            ..['id'] = 5
            ..['team'] = 2,
        ),
        expected,
      );
      expect(
        [for (final (bound, _) in driver.asked) bound],
        [
          [1],
          [9],
        ],
      );
    }
  });

  test('the row that unique skips is the one that was sent', () async {
    const rules = {
      'team': 'required|exists:teams,id',
      'email': 'required|unique:users,email,[id]',
    };
    await known(rules);
    final input = <String, Object?>{'team': 1, 'email': 'a@x.io', 'id': 7};
    await outcome(() => _Form(input, rules).validateRequest(Request.fake()), [
      1,
      0,
    ], () => input['id'] = 8);
    expect(driver.asked.last.$1, ['a@x.io', '7']);
  });

  test('also where it is the only rule that waits', () async {
    const rules = {'email': 'required|unique:users,email,[id]'};
    await known(rules);
    final input = <String, Object?>{'email': 'a@x.io', 'id': 7};
    expect(
      await outcome(
        () => _Form(input, rules).validateRequest(Request.fake()),
        [0],
        () => input
          ..['id'] = 8
          ..['email'] = 'b@x.io',
      ),
      {'email': 'a@x.io'},
    );
    expect(driver.asked.single.$1, ['a@x.io', '7']);
  });

  test('a map with names of its own is asked by those names', () async {
    await known(two);
    final input = _AnyCase({'ID': 1, 'TEAM': 9});
    expect(
      await outcome(() => _Form(input, two).validateRequest(Request.fake()), [
        1,
        0,
      ], () => input['team'] = 2),
      {
        'team': ['No such team'],
      },
    );
  });
}

/// Finds a key in any case, as a map of an application can.
final class _AnyCase extends MapBase<String, Object?> {
  _AnyCase(Map<String, Object?> values) {
    addAll(values);
  }

  final Map<String, Object?> _values = {};

  @override
  Iterable<String> get keys => _values.keys;
  @override
  Object? operator [](Object? key) => _values['$key'.toUpperCase()];
  @override
  void operator []=(String key, Object? value) =>
      _values[key.toUpperCase()] = value;
  @override
  bool containsKey(Object? key) => _values.containsKey('$key'.toUpperCase());
  @override
  Object? remove(Object? key) => _values.remove('$key'.toUpperCase());
  @override
  void clear() => _values.clear();
}
