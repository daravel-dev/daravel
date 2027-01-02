import 'dart:collection';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query/write_texts.dart';
import 'package:test/test.dart';

/// Quotes with brackets, and says it is SQLite's dialect.
class _Bracketed extends QueryGrammar {
  @override
  SqlDialect get dialect => .sqlite;
  @override
  String parameter(int index) => '@p$index';
  @override
  String get quoteOpen => '[';
  @override
  String get quoteClose => ']';
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Writes its inserts in its own way.
final class _WithHint extends _Bracketed {
  @override
  CompiledQuery compileInsert(
    String table,
    List<Map<String, Object?>> rows, {
    bool ignore = false,
  }) {
    final plain = super.compileInsert(table, rows, ignore: ignore);
    return CompiledQuery('/* mine */ ${plain.sql}', plain.bindings);
  }
}

QueryAst _where(
  String table,
  List<WhereClause> wheres, [
  void Function(QueryAst query)? change,
]) {
  final query = QueryAst(table)..wheres.addAll(wheres);
  change?.call(query);
  return query;
}

/// A row that counts how often its values are gone through.
final class _Counted extends MapView<String, Object?> {
  _Counted(super.map);

  int passes = 0;

  @override
  void forEach(void Function(String key, Object? value) action) {
    passes++;
    super.forEach(action);
  }
}

typedef _Write = CompiledQuery Function(QueryGrammar grammar);

/// Writes that differ in one thing each. Values have the statement's number,
/// so bindings of another would show.
Map<String, _Write> _writes() {
  const id = BasicWhere('id', '=', 7);
  const gone = NullWhere('deleted_at');
  CompiledQuery update(QueryGrammar g, QueryAst q, [Map<String, Object?>? v]) =>
      g.compileUpdate(q, v ?? {'a': 1, 'b': 2});
  return {
    // Inserts.
    'insert': (g) => g.compileInsert('t', [
      {'a': 1, 'b': 2},
    ]),
    'insert, other values': (g) => g.compileInsert('t', [
      {'a': null, 'b': DateTime.utc(2026)},
    ]),
    'insert, other order': (g) => g.compileInsert('t', [
      {'b': 1, 'a': 2},
    ]),
    'insert, fewer': (g) => g.compileInsert('t', [
      {'a': 1},
    ]),
    'insert, more': (g) => g.compileInsert('t', [
      {'a': 1, 'b': 2, 'c': 3},
    ]),
    'insert, names run together': (g) => g.compileInsert('t', [
      {'ab': 1},
    ]),
    'insert, empty': (g) => g.compileInsert('t', [<String, Object?>{}]),
    'insert, table': (g) => g.compileInsert('u', [
      {'a': 1, 'b': 2},
    ]),
    'insert, schema': (g) => g.compileInsert('s.t', [
      {'a': 1, 'b': 2},
    ]),
    'insert, prefix': (g) => g.compileInsert('app_t', [
      {'a': 1, 'b': 2},
    ]),
    'insert, two rows': (g) => g.compileInsert('t', [
      {'a': 1, 'b': 2},
      {'a': 3, 'b': 4},
    ]),
    'insert, raw': (g) => g.compileInsert('t', [
      {'a': const RawExpression('now()'), 'b': 2},
    ]),
    'insert, raw with a binding': (g) => g.compileInsert('t', [
      {
        'a': const RawExpression('abs(?)', [5]),
        'b': 2,
      },
    ]),
    'insert, ignore': (g) => g.compileInsert('t', [
      {'a': 1, 'b': 2},
    ], ignore: true),
    'insert, id': (g) => g.compileInsertGetId('t', {'a': 1, 'b': 2}, 'id'),
    'insert, other id': (g) =>
        g.compileInsertGetId('t', {'a': 1, 'b': 2}, 'uid'),
    'insert, raw, id': (g) => g.compileInsertGetId('t', {
      'a': const RawExpression('now()'),
      'b': 2,
    }, 'id'),
    'upsert': (g) => g.compileUpsert(
      't',
      [
        {'a': 1, 'b': 2},
      ],
      ['a'],
      ['b'],
    ),
    'upsert, nothing': (g) => g.compileUpsert(
      't',
      [
        {'a': 1, 'b': 2},
      ],
      ['a'],
      [],
    ),
    // Updates.
    'update': (g) => update(g, _where('t', [id])),
    'update, order': (g) => update(g, _where('t', [id]), {'b': 1, 'a': 2}),
    'update, fewer': (g) => update(g, _where('t', [id]), {'a': 1}),
    'update, table': (g) => update(g, _where('u', [id])),
    'update, alias': (g) => update(g, _where('t as x', [id])),
    'update, column': (g) =>
        update(g, _where('t', [const BasicWhere('t.id', '=', 7)])),
    'update, operator': (g) =>
        update(g, _where('t', [const BasicWhere('id', '<>', 7)])),
    'update, escaped': (g) => update(
      g,
      _where('t', [const BasicWhere('id', '=', '7', escaped: true)]),
    ),
    'update, soft': (g) => update(g, _where('t', [id, gone])),
    'update, soft, not': (g) =>
        update(g, _where('t', [id, const NullWhere('deleted_at', not: true)])),
    'update, soft, or': (g) => update(
      g,
      _where('t', [id, const NullWhere('deleted_at', boolean: 'OR')]),
    ),
    'update, soft, column': (g) =>
        update(g, _where('t', [id, const NullWhere('gone_at')])),
    'update, soft first': (g) => update(g, _where('t', [gone, id])),
    'update, two keys': (g) =>
        update(g, _where('t', [id, const BasicWhere('b', '=', 8)])),
    'update, all': (g) => update(g, _where('t', [])),
    'update, limit': (g) =>
        update(g, _where('t', [id], (query) => query.limit = 1)),
    'update, raw key': (g) => update(
      g,
      _where('t', [const BasicWhere('id', '=', RawExpression('1 + 1'))]),
    ),
    'update, raw column': (g) => update(
      g,
      _where('t', [const BasicWhere(RawExpression('lower(id)'), '=', 'x')]),
    ),
    'update, subquery': (g) => update(
      g,
      _where('t', [BasicWhere('id', '=', QueryAst('u')..columns.add('id'))]),
    ),
    'update, raw': (g) => update(g, _where('t', [id]), {
      'a': const RawExpression('a + 1'),
      'b': 2,
    }),
    'update, JSON': (g) =>
        update(g, _where('t', [id]), {'meta->a': 'x', 'b': 2}),
    'update, JSON key': (g) =>
        update(g, _where('t', [const BasicWhere('meta->id', '=', 7)])),
    'update, JSON null': (g) =>
        update(g, _where('t', [id, const NullWhere('meta->gone')])),
    // Deletes.
    'delete': (g) => g.compileDelete(_where('t', [id])),
    'delete, table': (g) => g.compileDelete(_where('u', [id])),
    'delete, column': (g) =>
        g.compileDelete(_where('t', [const BasicWhere('t.id', '=', 7)])),
    'delete, soft': (g) => g.compileDelete(_where('t', [id, gone])),
    'delete, all': (g) => g.compileDelete(_where('t', [])),
    'delete, limit': (g) =>
        g.compileDelete(_where('t', [id], (query) => query.limit = 1)),
  };
}

void main() {
  test('a row with SQL among its values is looked at once for its key', () {
    final row = _Counted({'a': RawExpression('now()'), 'b': 1});
    final insert = QueryGrammar.forDialect(.postgres)
        .compileInsertGetId('t', row, 'id');
    expect(
      insert.sql,
      r'INSERT INTO "t" ("a", "b") VALUES (now(), $1) RETURNING "id"',
    );
    expect(insert.bindings, [1]);
    expect(row.passes, 1);
  });

  setUp(WriteTexts.clear);

  final grammars = <String, QueryGrammar>{
    for (final dialect in SqlDialect.values)
      dialect.name: QueryGrammar.forDialect(dialect),
    'custom': _Bracketed(),
  };

  test('a write has the text and values it has when compiled alone, '
      'whatever was compiled before it, in any dialect', () {
    final writes = _writes();
    String run(QueryGrammar grammar, _Write write) {
      try {
        final CompiledQuery(:sql, :bindings) = write(grammar);
        // A number and its text are told apart.
        final typed = [
          for (final value in bindings) (value.runtimeType, value),
        ];
        return '$sql $typed';
      } on Object catch (error) {
        return '${error.runtimeType}';
      }
    }

    final all = [
      for (final grammar in grammars.keys)
        for (final write in writes.keys) (grammar, write),
    ];
    final alone = <(String, String), String>{};
    for (final (grammar, write) in all) {
      WriteTexts.clear();
      alone[(grammar, write)] = run(grammars[grammar]!, writes[write]!);
    }
    final random = Random(1);
    WriteTexts.clear();
    for (var round = 0; round < 40; round++) {
      for (final one in [...all]..shuffle(random)) {
        expect(
          run(grammars[one.$1]!, writes[one.$2]!),
          alone[one],
          reason: '$one, round $round',
        );
      }
    }
    expect(WriteTexts.length, greaterThan(50));
  });

  test('the texts of each dialect', () {
    for (var i = 0; i < 2; i++) {
      (String, String, String) of(SqlDialect dialect) {
        final grammar = QueryGrammar.forDialect(dialect);
        final query = _where('t', [const BasicWhere('id', '=', 7)]);
        return (
          grammar.compileInsertGetId('t', {'a': 1, 'b': 2}, 'id').sql,
          grammar.compileUpdate(query, {'a': 1, 'b': 2}).sql,
          grammar.compileDelete(query).sql,
        );
      }

      expect(of(.sqlite), (
        'INSERT INTO "t" ("a", "b") VALUES (?, ?) RETURNING "t"."id"',
        'UPDATE "t" SET "a" = ?, "b" = ? WHERE "id" = ?',
        'DELETE FROM "t" WHERE "id" = ?',
      ));
      expect(of(.postgres), (
        r'INSERT INTO "t" ("a", "b") VALUES ($1, $2) RETURNING "id"',
        r'UPDATE "t" SET "a" = $1, "b" = $2 WHERE "id" = $3',
        r'DELETE FROM "t" WHERE "id" = $1',
      ));
      for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
        expect(of(dialect), (
          'INSERT INTO `t` (`a`, `b`) VALUES (?, ?)',
          'UPDATE `t` SET `a` = ?, `b` = ? WHERE `id` = ?',
          'DELETE FROM `t` WHERE `id` = ?',
        ));
      }
    }
  });

  test('an insert that ignores says so, after one that does not too', () {
    String of(SqlDialect dialect, {required bool ignore}) =>
        QueryGrammar.forDialect(dialect).compileInsert('t', [
          {'a': 1},
        ], ignore: ignore).sql;
    for (final dialect in SqlDialect.values) {
      for (var i = 0; i < 2; i++) {
        expect(of(dialect, ignore: true), switch (dialect) {
          .sqlite => 'INSERT OR IGNORE INTO "t" ("a") VALUES (?)',
          .postgres =>
            r'INSERT INTO "t" ("a") VALUES ($1) ON CONFLICT DO NOTHING',
          _ => 'INSERT IGNORE INTO `t` (`a`) VALUES (?)',
        });
        expect(of(dialect, ignore: false), switch (dialect) {
          .sqlite => 'INSERT INTO "t" ("a") VALUES (?)',
          .postgres => r'INSERT INTO "t" ("a") VALUES ($1)',
          _ => 'INSERT INTO `t` (`a`) VALUES (?)',
        });
      }
    }
  });

  test('a JSON path is written with a value of its own', () {
    final grammar = QueryGrammar.forDialect(.postgres);
    for (var i = 0; i < 2; i++) {
      final update = grammar.compileUpdate(
        _where('t', [const BasicWhere('meta->id', '=', 7)]),
        {'meta->a': 'x'},
      );
      expect(
        update.sql,
        'UPDATE "t" SET "meta" = '
        "jsonb_set(coalesce(\"meta\"::jsonb, '{}'::jsonb), '{\"a\"}', "
        "\$1::jsonb) WHERE \"meta\"->>'id' = \$2",
      );
      expect(update.bindings, ['"x"', '7']);
    }
  });

  test('nor is one kept when only a column that is set is a JSON path', () {
    WriteTexts.clear();
    final grammar = QueryGrammar.forDialect(.postgres);
    final byId = _where('t', [const BasicWhere('id', '=', 7)]);
    grammar.compileUpdate(byId, {'meta': 'x'});
    expect(WriteTexts.length, 1);
    for (var i = 0; i < 2; i++) {
      final update = grammar.compileUpdate(byId, {'meta->a': 'x'});
      expect(update.sql, contains('jsonb_set'));
      expect(update.bindings, ['"x"', 7]);
    }
    expect(WriteTexts.length, 1);
  });

  test('a grammar of the application keeps none, and gets none', () {
    final custom = _Bracketed();
    final sqlite = QueryGrammar.forDialect(.sqlite);
    String insert(QueryGrammar grammar) =>
        grammar.compileInsertGetId('t', {'a': 1}, 'id').sql;
    expect(insert(custom), 'INSERT INTO [t] ([a]) VALUES (@p1) RETURNING [id]');
    expect(WriteTexts.length, 0);
    expect(
      insert(sqlite),
      'INSERT INTO "t" ("a") VALUES (?) RETURNING "t"."id"',
    );
    expect(insert(custom), 'INSERT INTO [t] ([a]) VALUES (@p1) RETURNING [id]');
  });

  test('a grammar of the application that writes its inserts itself does so '
      'for one that gives back its key', () {
    for (final value in [1, RawExpression('now()')]) {
      final row = {'a': value};
      final insert = _WithHint().compileInsertGetId('t', row, 'id');
      final plain = _Bracketed().compileInsertGetId('t', row, 'id');
      expect(insert.sql, '/* mine */ ${plain.sql}');
      expect(insert.bindings, plain.bindings);
    }
  });

  test('nor does a grammar under the name of another dialect', () {
    const wrong = MySqlQueryGrammar(SqlDialect.postgres);
    final right = QueryGrammar.forDialect(.postgres);
    final query = _where('t', [const BasicWhere('id', '=', 7)]);
    for (final first in [wrong, right]) {
      WriteTexts.clear();
      first.compileDelete(query);
      expect(wrong.compileDelete(query).sql, 'DELETE FROM `t` WHERE `id` = ?');
      expect(
        right.compileDelete(query).sql,
        r'DELETE FROM "t" WHERE "id" = $1',
      );
    }
  });

  test('a name that is no name is refused each time', () {
    for (final grammar in grammars.values) {
      for (var i = 0; i < 3; i++) {
        for (final name in ['a"; drop table x', 'a`b', 'a]b', '']) {
          final reason = '$name in ${grammar.runtimeType}';
          final byKey = _where('t', [const BasicWhere('id', '=', 7)]);
          expect(
            () => grammar.compileInsertGetId('t', {name: 1}, 'id'),
            throwsArgumentError,
            reason: reason,
          );
          expect(
            () => grammar.compileInsert(name, [
              {'a': 1},
            ]),
            throwsArgumentError,
            reason: reason,
          );
          expect(
            () => grammar.compileUpdate(byKey, {name: 1}),
            throwsArgumentError,
            reason: reason,
          );
          expect(
            () =>
                grammar.compileDelete(_where('t', [BasicWhere(name, '=', 7)])),
            throwsArgumentError,
            reason: reason,
          );
        }
      }
    }
    expect(WriteTexts.length, 0);
  });

  test('what the caller does with its bindings stays there', () {
    final grammar = QueryGrammar.forDialect(.sqlite);
    final row = {'a': 1};
    final first = grammar.compileInsertGetId('t', row, 'id');
    row['a'] = 2;
    expect(first.bindings, [1]);
    first.bindings.add(3);
    expect(grammar.compileInsertGetId('t', row, 'id').bindings, [2]);
  });

  test('tables and columns that are made up do not fill the memory', () {
    final grammar = QueryGrammar.forDialect(.postgres);
    for (var round = 0; round < 2; round++) {
      for (var i = 0; i < 1200; i++) {
        expect(
          grammar.compileInsertGetId('t$i', {'a': 1}, 'id').sql,
          'INSERT INTO "t$i" ("a") VALUES (\$1) RETURNING "id"',
        );
        expect(
          grammar.compileInsertGetId('t', {'c$i': 1}, 'id').sql,
          'INSERT INTO "t" ("c$i") VALUES (\$1) RETURNING "id"',
        );
      }
    }
    expect(
      WriteTexts.length,
      lessThanOrEqualTo(WriteTexts.tables + WriteTexts.perTable),
    );
  });

  test('a date has its own second', () {
    final times = [
      for (final text in [
        '2026-12-23 10:00:00.000Z',
        '2026-12-23 10:00:00.999999Z',
        '2026-12-23 10:00:01.000Z',
        '1970-01-01 00:00:00.000Z',
        '1970-01-01 00:00:01.000Z',
        '1969-12-31 23:59:59.500Z',
        '0001-01-01 00:00:00.000Z',
        '9999-12-31 23:59:59.000Z',
      ])
        DateTime.parse(text),
    ];
    String plain(DateTime time) =>
        time.toUtc().toIso8601String().substring(0, 19).replaceFirst('T', ' ');
    for (final a in times) {
      for (final b in times) {
        expect(formatDateTime(a), plain(a));
        expect(formatDateTime(b.toLocal()), plain(b));
      }
    }
  });
}
