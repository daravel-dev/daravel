import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query/write_texts.dart';
import 'package:test/test.dart';

/// `exists` and `unique` keep the text of their count and ask the driver for
/// it themselves. It is the one that `where(…).count()` sends, on every
/// dialect, with the same values, whatever the request sent.
final class _Recorder implements DatabaseDriver {
  _Recorder(this.dialect);

  @override
  final SqlDialect dialect;

  final List<(String, List<Object?>)> asked = [];

  /// What a count gives: MySQL's and PostgreSQL's drivers may give a text.
  Object? count = 0;

  @override
  String get name => 'recorder';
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
  ]) async {
    asked.add((sql, bindings));
    return [
      {'aggregate': count},
    ];
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// As a configuration names the driver, which says the dialect.
String _name(SqlDialect dialect) =>
    dialect == .postgres ? 'pgsql' : dialect.name;

DatabaseManager _recorded(_Recorder driver) => DatabaseManager(
  DatabaseConfig(
    defaultConnection: 'recorder',
    connections: {
      'recorder': ConnectionConfig(
        driver: _name(driver.dialect),
        database: 'none',
      ),
    },
  ),
  drivers: {_name(driver.dialect): (_, _) => driver},
);

void main() {
  setUp(WriteTexts.clear);

  for (final dialect in SqlDialect.values) {
    test('what 1.0 is looked for as, on ${dialect.name}', () async {
      final driver = _Recorder(dialect);
      final db = _recorded(driver);
      addTearDown(db.closeAll);
      final container = Container()..instance<DatabaseManager>(db);
      Future<Object?> bound(String rules, Object? value) async {
        driver.asked.clear();
        final input = {'id': value};
        await Validator(input, {'id': rules}, container: container).run();
        return driver.asked.single.$2.first;
      }

      // A column of integers of PostgreSQL refuses `1.0`. One of texts has it
      // so where it was written so, which only MySQL does not.
      final (asItIs, ofNumbers) = switch (dialect) {
        .mysql || .mariadb => (isA<String>(), isA<String>()),
        .postgres => (isA<double>(), isA<int>()),
        .sqlite => (isA<double>(), isA<double>()),
      };
      for (final rule in ['exists:users,id', 'unique:users,id']) {
        expect(await bound(rule, 1.0), asItIs, reason: rule);
        for (final number in ['numeric', 'integer']) {
          final rules = '$number|$rule';
          expect(await bound(rules, 1.0), ofNumbers, reason: rules);
        }
        expect(
          await bound('numeric|$rule', 1.5),
          dialect.isMySqlFamily ? '1.5' : 1.5,
          reason: rule,
        );
      }
    });

    test('the statement of a count, on ${dialect.name}', () async {
      final driver = _Recorder(dialect);
      final db = _recorded(driver);
      addTearDown(db.closeAll);
      final container = Container()..instance<DatabaseManager>(db);
      bool isText(Object? value) => dialect.isMySqlFamily && value is num;

      Future<List<String>> failed(Rule rule, Object? value) async {
        final validator = Validator(
          {'email': value, 'own': '7'},
          {
            'email': [rule],
          },
          container: container,
        );
        await validator.run();
        return validator.failed()['email'] ?? const [];
      }

      QueryBuilder of(String table, String column, Object? value) =>
          db.table(table).where(column, isText(value) ? '$value' : value);
      final values = <Object?>['a@x.io', 'x' * 300, '7', 7, 0, -3, 2.5, null];
      for (var round = 0; round < 2; round++) {
        for (final value in values) {
          final cases = <(Rule, QueryBuilder)>[
            (Rules.exists('users'), of('users', 'email', value)),
            (Rules.exists('users', 'id'), of('users', 'id', value)),
            (Rules.exists('app.users', 'id'), of('app.users', 'id', value)),
            (Rules.unique('users'), of('users', 'email', value)),
            for (final (skipped, given) in [(7, 7), ('x', 'x')])
              (
                Rules.unique('users', 'email', skipped),
                of('users', 'email', value).where('id', '<>', given),
              ),
            (
              Rules.unique('users', 'email', 7, 'staff_id'),
              of('users', 'email', value).where('staff_id', '<>', 7),
            ),
            (
              const UniqueRule('users', column: 'email', ignoreFrom: 'own'),
              of('users', 'email', value).where('id', '<>', '7'),
            ),
            (
              Rules.exists('users').where((q) => q.whereNull('gone')),
              of('users', 'email', value).whereNull('gone'),
            ),
            (
              Rules.unique('users').where((q) => q.where('team', 3)),
              of('users', 'email', value).where('team', 3),
            ),
          ];
          for (final (rule, query) in cases) {
            driver.asked.clear();
            await failed(rule, value);
            await query.count();
            final [asked, expected] = driver.asked;
            expect(asked.$1, expected.$1);
            expect(asked.$2, expected.$2);
            expect(
              [for (final value in asked.$2) value.runtimeType],
              [for (final value in expected.$2) value.runtimeType],
            );
          }
        }
      }
      expect(WriteTexts.length, 5);

      for (final (count, isThere) in [
        (0, false),
        (1, true),
        (12, true),
        ('0', false),
        ('3', true),
      ]) {
        driver.count = count;
        expect(
          await failed(Rules.exists('users'), 'a'),
          isThere ? isEmpty : ['exists'],
        );
        expect(
          await failed(Rules.unique('users'), 'a'),
          isThere ? ['unique'] : isEmpty,
        );
      }
    });
  }

  test('a name that is none is refused each time', () async {
    final container = Container()
      ..instance<DatabaseManager>(_recorded(_Recorder(.sqlite)));
    for (final (table, column) in [
      ('users; drop', 'id'),
      ('users as people', 'id'),
      ('', 'id'),
      ('app..users', 'id'),
      ('app.', 'id'),
      ('1users', 'id'),
      ('usérs', 'id'),
      ('users', '1d'),
      ('users', ''),
      ('users', 'a-b'),
      ('users', 'a.b'),
      ('users', 'id\n'),
      ('users', 'a`b'),
      ('users', 'a[b'),
      ('users', 'a@b'),
      ('users', 'a{b'),
      ('users', 'a/b'),
      ('users', 'a:b'),
    ]) {
      for (final rule in [
        Rules.exists(table, column),
        Rules.unique(table, column),
      ]) {
        await expectLater(
          Validator(
            {'id': 1},
            {
              'id': [rule],
            },
            container: container,
          ).run(),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              'Invalid SQL identifier',
            ),
          ),
          reason: '$table $column',
        );
      }
    }
  });
}
