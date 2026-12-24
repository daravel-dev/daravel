import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query/select_texts.dart';
import 'package:test/test.dart';

import 'support/random_queries.dart';

/// What [compile] gives, or how it refuses.
(String, List<Object?>) _outcome(CompiledQuery Function() compile) {
  try {
    final CompiledQuery(:sql, :bindings) = compile();
    return (sql, bindings);
  } on Error catch (error) {
    return ('$error', const []);
  }
}

/// [compile] with every text made anew, and again with those kept.
String _checked(CompiledQuery Function() compile) {
  SelectTexts.enabled = false;
  final (sql, bindings) = _outcome(compile);
  SelectTexts.enabled = true;
  for (var i = 0; i < 2; i++) {
    final (kept, values) = _outcome(compile);
    if (kept != sql || !_same(values, bindings)) {
      fail('made anew: $sql  $bindings\nkept:      $kept  $values');
    }
    if (i == 1) {
      return kept;
    }
  }
  return sql;
}

/// The same objects in the same order.
bool _same(List<Object?> a, List<Object?> b) =>
    a.length == b.length &&
    a.indexed.every((e) => identical(e.$2, b[e.$1]) || e.$2 == b[e.$1]);

/// `KEPT_SQL_SHAPES=100000 dart test test/database/select_texts_test.dart`
/// for more of them.
final int _shapes = int.parse(
  Platform.environment['KEPT_SQL_SHAPES'] ?? '5000',
);

void main() {
  setUp(SelectTexts.clear);
  tearDown(() => SelectTexts.enabled = true);

  test('a kept text is the text of its query, for every query', () {
    final db = fourDialects();
    final random = Random(133);
    final texts = Set<String>.identity();
    var value = 0;
    var statements = 0;
    var again = 0;
    for (var shape = 0; shape < _shapes; shape++) {
      final rolls = [for (var i = 0; i < 80; i++) random.nextInt(1 << 30)];
      // The query, five that differ from it in one choice, and it once more.
      for (var i = 0; i < 7; i++) {
        final at = random.nextInt(40);
        final before = rolls[at];
        if (i > 0 && i < 6) {
          rolls[at] = random.nextInt(1 << 30);
        }
        for (final dialect in SqlDialect.values) {
          final query = RandomQuery(db, dialect.name, rolls, value).query().ast;
          final grammar = QueryGrammar.forDialect(dialect);
          for (final compile in [
            () => grammar.compileSelect(query),
            () => grammar.compileExists(query),
          ]) {
            again += texts.add(_checked(compile)) ? 0 : 1;
            statements++;
          }
        }
        value += 1000;
        rolls[at] = before;
      }
      if (texts.length > 100000) {
        texts.clear();
      }
    }
    printOnFailure('$statements statements, $again of a text seen before');
    // It would prove nothing if no text were found again.
    expect(again, greaterThan(statements ~/ 10));
  }, timeout: const Timeout.factor(20));

  test('models: scopes, tenants, trashed rows and the four dialects', () {
    final db = fourDialects();
    final random = Random(134);
    for (var i = 0; i < 4000; i++) {
      final dialect = SqlDialect.values[random.nextInt(4)];
      _tenant = random.nextInt(3);
      _schema = random.nextInt(3);
      final roll = random.nextInt(1 << 30);
      ModelQuery<_Note> query() {
        final q = _Note.of(dialect).query(db: db);
        if (roll & 1 == 0) {
          q.where('title', 'n$i').orWhere('id', i);
        }
        switch (roll >> 1 & 7) {
          case 0:
            q.withTrashed();
          case 1:
            q.onlyTrashed();
          case 2:
            q.withoutGlobalScopes();
          case 3:
            q.withoutGlobalScope('schema');
          case 4:
            q.scope('recent', [i]);
          case 5:
            q.whereKey(i).limit(1);
        }
        return roll >> 4 & 1 == 0 ? q : q.latest().forPage(i + 1);
      }

      final sql = _checked(() {
        final prepared = query().prepared();
        return CompiledQuery(prepared.toSql(), prepared.getBindings());
      });
      // Not only the same as without: the tenant's own.
      final scoped = roll >> 1 & 7 != 2;
      final bindings = query().prepared().getBindings();
      expect(sql.contains('tenant_id'), scoped);
      if (scoped) {
        expect(bindings, contains('tenant $_tenant'));
      }
      expect(
        sql.contains('region_$_schema'),
        scoped && roll >> 1 & 7 != 3,
        reason: sql,
      );
    }
  });

  test(
    'a connection that changes its database gets the SQL of the new one',
    () {
      String of(String driver) => DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'main',
          connections: {
            'main': ConnectionConfig(driver: driver, database: 'd'),
          },
        ),
      ).table('t').whereIn('id', [1, 2]).lockForUpdate().toSql();
      for (var i = 0; i < 3; i++) {
        expect(of('sqlite'), 'SELECT * FROM "t" WHERE "id" IN (?, ?)');
        expect(
          of('pgsql'),
          r'SELECT * FROM "t" WHERE "id" IN ($1, $2) FOR UPDATE',
        );
        expect(
          of('mysql'),
          'SELECT * FROM `t` WHERE `id` IN (?, ?) FOR UPDATE',
        );
      }
    },
  );

  test('the grammar of somebody else is asked each time', () {
    final query = QueryAst('t')
      ..wheres.add(const InWhere('id', [7, 8]))
      ..limit = 3;
    final own = QueryGrammar.forDialect(.sqlite);
    for (var i = 0; i < 2; i++) {
      expect(
        own.compileSelect(query).sql,
        'SELECT * FROM "t" WHERE "id" IN (?, ?) LIMIT ?',
      );
      final other = _Bracketed('v$i').compileSelect(query);
      expect(
        other.sql,
        'SELECT * FROM [t] WHERE [id] IN (@p1, @p2) TOP 3 /* v$i */',
      );
      expect(other.bindings, [7, 8]);
    }
    expect(SelectTexts.length, 1);
  });

  test('exists() of somebody else asks the select they write', () {
    final query = QueryAst('t')..wheres.add(const BasicWhere('id', '=', 7));
    final exists = _Hinting().compileExists(query);
    expect(
      exists.sql,
      'SELECT EXISTS(/* hint */ SELECT * FROM "t" WHERE "id" = ?) AS "exists"',
    );
    expect(exists.bindings, [7]);
  });

  // Statements with one hash and one number of pieces, so that only the
  // comparison of the pieces tells them apart. The hash is made of the
  // `hashCode` of each piece, so two pieces that share theirs are enough.
  group('two statements with one hash keep each their own text:', () {
    void expectApart(
      (CompiledQuery Function(), String) one,
      (CompiledQuery Function(), String) other,
    ) {
      for (var i = 0; i < 2; i++) {
        for (final (compile, sql) in [one, other]) {
          expect(compile().sql, sql);
        }
      }
      expect(SelectTexts.length, 2);
    }

    // Some 40,000 names have two that clash.
    final (first, second) = _clash([
      for (var i = 0; i < 400000; i++) ('t$i', '"t$i"'),
    ]);
    final grammar = QueryGrammar.forDialect(.sqlite);

    test('a name in the middle', () {
      (CompiledQuery Function(), String) of(String table) => (
        () => grammar.compileSelect(QueryAst(table)..limit = 1),
        'SELECT * FROM "$table" LIMIT ?',
      );
      expectApart(of(first), of(second));
    });

    test('the last piece', () {
      (CompiledQuery Function(), String) of(String table) => (
        () => grammar.compileSelect(QueryAst(table)),
        'SELECT * FROM "$table"',
      );
      expectApart(of(first), of(second));
    });

    test('the values of an IN, on SQLite and on PostgreSQL', () {
      // The piece of a list: how many, and above it the number of the first
      // placeholder, which SQLite has not.
      final (one, other) = _clash([
        for (var n = 1; n <= 500; n++) ...[
          ((SqlDialect.sqlite, n), n),
          ((SqlDialect.postgres, n), 0x100000000 + n),
        ],
      ]);
      (CompiledQuery Function(), String) of((SqlDialect, int) list) {
        final (dialect, n) = list;
        final holes = [
          for (var i = 1; i <= n; i++) dialect == .sqlite ? '?' : '\$$i',
        ];
        return (
          () => QueryGrammar.forDialect(dialect).compileSelect(
            QueryAst('t')..wheres.add(InWhere('id', List.filled(n, 1))),
          ),
          'SELECT * FROM "t" WHERE "id" IN (${holes.join(', ')})',
        );
      }

      expectApart(of(one), of(other));
    });
  });

  test('the texts kept have a bound, and one in use stays', () {
    final grammar = QueryGrammar.forDialect(.postgres);
    String of(String table) => grammar.compileSelect(QueryAst(table)).sql;
    final used = of('used');
    for (var i = 0; i < 20000; i++) {
      expect(of('t$i'), 'SELECT * FROM "t$i"');
      expect(identical(of('used'), used), isTrue);
    }
    expect(SelectTexts.length, lessThanOrEqualTo(SelectTexts.places));

    SelectTexts.clear();
    // SQL of the application, and a text that is too long.
    grammar
      ..compileSelect(QueryAst('t')..wheres.add(const RawWhere('a = 1')))
      ..compileSelect(
        QueryAst('t')..wheres.add(InWhere('id', List.filled(5000, 1))),
      );
    expect(SelectTexts.length, 0);
  });
}

/// The first two of [choices] whose pieces differ and share their `hashCode`.
(T, T) _clash<T>(Iterable<(T, Object)> choices) {
  final seen = <int, (T, Object)>{};
  for (final (choice, piece) in choices) {
    final before = seen[piece.hashCode];
    if (before != null && before.$2 != piece) {
      return (before.$1, choice);
    }
    seen[piece.hashCode] = (choice, piece);
  }
  throw StateError('No two pieces clash: this test would prove nothing.');
}

int _tenant = 0;
int _schema = 0;

final class _Note extends Model {
  _Note(this._definition);

  final ModelDefinition<_Note> _definition;

  @override
  ModelDefinition<_Note> get modelDefinition => _definition;

  static final Map<SqlDialect, ModelDefinition<_Note>> _definitions = {};

  static ModelDefinition<_Note> of(SqlDialect dialect) =>
      _definitions[dialect] ??= ModelDefinition<_Note>(
        table: 'notes',
        connection: dialect.name,
        factory: () => _Note(of(dialect)),
        softDeletes: true,
        // By value, and by name.
        globalScopes: [(q) => q.where('tenant_id', 'tenant $_tenant')],
        namedGlobalScopes: {
          'schema': (q) => q.whereExists(
            q.builder.newQuery('region_$_schema.members').where('active', 1),
          ),
        },
        scopes: {
          'recent': (q, args) =>
              q.where('id', '>', args[0]).orWhereNull('title'),
        },
      );
}

/// Says that it is SQLite's, and writes something else each time.
final class _Bracketed extends QueryGrammar {
  _Bracketed(this.mark);
  final String mark;
  @override
  SqlDialect get dialect => .sqlite;
  @override
  String parameter(int index) => '@p$index';
  @override
  String get quoteOpen => '[';
  @override
  String get quoteClose => ']';
  @override
  String compileLimitOffset(int? limit, int? offset, Compilation c) =>
      ' TOP $limit';
  @override
  String lockClause(LockMode mode) => ' /* $mark */';
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Puts a hint before each select.
final class _Hinting extends QueryGrammar {
  @override
  SqlDialect get dialect => .sqlite;
  @override
  String parameter(int index) => '?';
  @override
  CompiledQuery compileSelect(QueryAst query) {
    final CompiledQuery(:sql, :bindings) = super.compileSelect(query);
    return CompiledQuery('/* hint */ $sql', bindings);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
