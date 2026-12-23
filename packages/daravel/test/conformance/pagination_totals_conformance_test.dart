@Tags(['conformance'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'pagination_edges_support.dart' show edgeGrammars, sameJson;

const _golden = 'test/conformance/fixtures/laravel_pagination_totals.json';
const _generator = '../../tool/conformance/laravel_pagination_totals.php';

const _distinctRows =
    'Laravel counts a DISTINCT query as if it had none, 6 for its 3 rows; '
    'Daravel counts the rows it returns';
const _postgresLock =
    'Laravel locks the count as well, which PostgreSQL refuses; Daravel '
    'locks the page there, not its count';
const _orderedForNothing =
    'Laravel orders the rows it counts; Daravel does not where no limit '
    'or offset makes the order choose them';
const _joinedColumns =
    'Laravel selects `*` here, two columns named `id`, which MySQL refuses; '
    'Daravel the columns of the table alone, as both do to count a page';
const _rawExpression =
    'Laravel selects the expression, which has no name to be read by, and '
    'fails; Daravel reads the columns of the table';
const _orderedGroups =
    'Laravel reads the first group in the order of the query; Daravel '
    'reads the first one the database gives, as it leaves the order out';

/// The cases where Daravel differs from Laravel by design, each with the
/// reason and, where one is given, the only grammars in which it does.
const _differences = <String, (String, Set<String>)>{
  'distinct': (_distinctRows, {'mysql', 'pgsql', 'sqlite'}),
  'count-distinct': (_distinctRows, {'mysql', 'pgsql', 'sqlite'}),
  'locked': (_postgresLock, {'pgsql'}),
  'locked-shared': (_postgresLock, {'pgsql'}),
  'locked-grouped': (_postgresLock, {'pgsql'}),
  'sum-having-join-raw-expression': (_rawExpression, {'mysql', 'pgsql'}),
  'count-having-join': (_joinedColumns, {'mysql', 'pgsql', 'sqlite'}),
  'count-union-ordered': (_orderedForNothing, {'mysql', 'pgsql', 'sqlite'}),
  'count-grouped-ordered': (_orderedGroups, {'mysql', 'pgsql', 'sqlite'}),
};

/// The outcomes that differ by design; every other one is Laravel's.
const _outcomes = <String, Object?>{
  'distinct': {
    'total': 3,
    'data': [
      {'kind': 'a'},
      {'kind': 'b'},
    ],
  },
  'count-distinct': {'value': 3},
  'sum-having-join-raw-expression': {'value': 28},
};

/// Records each statement, and answers an aggregate with 9 and a page with
/// no rows, as the generator does.
final class _Recording implements DatabaseDriver {
  _Recording(this.name, this.dialect);

  @override
  final String name;

  @override
  final SqlDialect dialect;

  final List<(String, List<Object?>)> statements = [];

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
    statements.add((sql, List.of(bindings)));
    return [
      if (sql.contains('aggregate')) {'aggregate': 9},
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The calls of a case on `items` of [db].
QueryBuilder _build(DatabaseManager db, List<Object?> calls) {
  final query = db.table('items');
  for (final call in calls) {
    final [method, ...args] = call! as List<Object?>;
    List<Object> columns() => (args[0]! as List<Object?>).cast<Object>();
    List<Object?> bindings() =>
        args.length > 1 ? args[1]! as List<Object?> : const [];
    switch (method) {
      case 'select':
        query.select(columns());
      case 'selectRaw':
        query.selectRaw(args[0]! as String, bindings());
      case 'distinct':
        query.distinct();
      case 'join':
        query.join(
          args[0]! as String,
          args[1]!,
          args[2]! as String,
          args[3]! as String,
        );
      case 'where':
        args.length == 2
            ? query.where(args[0]!, args[1])
            : query.where(args[0]!, args[1], args[2]);
      case 'groupBy':
        query.groupBy(columns());
      case 'having':
        query.having(args[0]!, args[1]! as String, args[2]);
      case 'havingRaw':
        query.havingRaw(args[0]! as String, bindings());
      case 'orderBy':
        query.orderBy(args[0]!);
      case 'orderByDesc':
        query.orderBy(args[0]!, 'desc');
      case 'orderByRaw':
        query.orderByRaw(args[0]! as String, bindings());
      case 'limit':
        query.limit(args[0]! as int);
      case 'offset':
        query.offset(args[0]! as int);
      case 'union' || 'unionAll':
        query.union(
          _build(db, args[0]! as List<Object?>),
          all: method == 'unionAll',
        );
      case 'lockForUpdate':
        query.lockForUpdate();
      case 'sharedLock':
        query.sharedLock();
      default:
        throw UnsupportedError('$method');
    }
  }
  return query;
}

/// The call that runs the query of a case.
Future<Map<String, Object?>> _finish(
  QueryBuilder query,
  List<Object?> end,
) async {
  final [method, ...args] = end;
  if (method == 'paginate') {
    final page = await query.paginate(
      perPage: args[0]! as int,
      page: args[1]! as int,
    );
    return {'total': page.total, 'data': page.items};
  }
  final column = switch (args.firstOrNull) {
    {'raw': final String sql} => RawExpression(sql),
    final name => name ?? '*',
  };
  return {
    'value': switch (method) {
      'count' => await query.count(column),
      'sum' => await query.sum(column),
      'avg' => await query.avg(column),
      'min' => await query.min(column),
      'max' => await query.max(column),
      _ => throw UnsupportedError('$method'),
    },
  };
}

/// A statement of either framework in one form: keywords in lower case,
/// `?` for a placeholder, limits and offsets in the statement, `offset 0`
/// left out, one name for the subquery an aggregate reads, which Laravel
/// calls `temp_table` or `aggregate_table`, and an aggregate's one row
/// without the `DISTINCT` Daravel writes before a `COUNT(DISTINCT ...)`.
List<Object?> _form(String sql, List<Object?> bindings) {
  final values = List.of(bindings);
  final text = StringBuffer();
  String? quote;
  for (final char in sql.replaceAll(RegExp(r'\$\d+'), '?').split('')) {
    if (quote == null && (char == '"' || char == '`')) {
      quote = char;
    } else if (char == quote) {
      quote = null;
    }
    text.write(quote == null ? char.toLowerCase() : char);
  }
  var index = 0;
  final written = '$text'.replaceAllMapped(RegExp('(limit |offset )?\\?'), (
    match,
  ) {
    if (match[1] case final clause?) {
      return '$clause${values.removeAt(index)}';
    }
    index++;
    return '?';
  });
  return [
    written
        .replaceAll(' offset 0', '')
        .replaceAll('temp_table', 'aggregate_table')
        .replaceAll('select distinct count(distinct', 'select count(distinct'),
    values,
  ];
}

/// The totals of `paginate()` and the aggregates of queries whose rows are
/// not those of their table, against Laravel: each row of the golden is a
/// query, the statements Laravel ran for it with three grammars, and what
/// it answered on SQLite.
///
/// The golden is `fixtures/laravel_pagination_totals.json`, recorded by
/// `tool/conformance/laravel_pagination_totals.php`; it names the versions
/// of Laravel, PHP and SQLite. The test needs no PHP.
void main() {
  final golden =
      jsonDecode(File(_golden).readAsStringSync()) as Map<String, Object?>;
  final rows = [
    for (final row in golden['rows']! as List<Object?>) row! as List<Object?>,
  ];

  test('the golden holds the cases of the generator, in order', () {
    expect(golden['laravel'], startsWith('13.'));
    final cases = [
      for (final line in File(_generator).readAsLinesSync())
        if (RegExp(r"^    '(\[.*\])',$").firstMatch(line) case final match?)
          jsonDecode(match.group(1)!),
    ];
    expect(cases, hasLength(45));
    expect([for (final row in rows) row.sublist(0, 3)], cases);
    expect({for (final row in rows) row[0]}, hasLength(rows.length));
    expect({for (final row in rows) row[0]}, containsAll(_differences.keys));
  });

  for (final [id, calls, end, sql, _] in rows) {
    test('$id', () async {
      final difference = _differences[id];
      for (final MapEntry(key: grammar, value: dialect)
          in edgeGrammars.entries) {
        final recording = _Recording(grammar, dialect);
        final db = DatabaseManager(
          DatabaseConfig(
            defaultConnection: grammar,
            connections: {
              grammar: ConnectionConfig(driver: grammar, database: 'totals'),
            },
          ),
          drivers: {grammar: (_, _) => recording},
        );
        addTearDown(db.closeAll);
        await _finish(
          _build(db, calls! as List<Object?>),
          end! as List<Object?>,
        );
        final daravel = [
          for (final (sql, bindings) in recording.statements)
            _form(sql, bindings),
        ];
        final laravel = [
          for (final statement
              in (sql! as Map<String, Object?>)[grammar]! as List<Object?>)
            if (statement case [final String sql, final List<Object?> bindings])
              _form(sql, bindings),
        ];
        // On SQLite Laravel read the case's rows: it read no page for a
        // total of 0, and nothing after a statement that failed.
        final compared = grammar == 'sqlite'
            ? daravel.take(laravel.length).toList()
            : daravel;
        final same = sameJson(compared, laravel);
        expect(
          same,
          !(difference?.$2.contains(grammar) ?? false),
          reason:
              '$grammar${difference == null ? '' : ' (${difference.$1})'}\n'
              '  Laravel ${jsonEncode(laravel)}\n'
              '  Daravel ${jsonEncode(daravel)}',
        );
      }
    });
  }

  group('on SQLite', () {
    late DatabaseManager db;

    setUp(() async {
      db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
      );
      await db.statement(
        'create table items (id integer primary key, kind text, n integer)',
      );
      await db.statement(
        'create table parts (id integer primary key, item_id integer)',
      );
      for (final row in golden['items']! as List<Object?>) {
        await db.statement(
          'insert into items values (?, ?, ?)',
          row! as List<Object?>,
        );
      }
      for (final row in golden['parts']! as List<Object?>) {
        await db.statement(
          'insert into parts values (?, ?)',
          row! as List<Object?>,
        );
      }
    });
    tearDown(() => db.closeAll());

    for (final [id, calls, end, _, outcome] in rows) {
      test('$id', () async {
        Object? answer;
        try {
          answer = await _finish(
            _build(db, calls! as List<Object?>),
            end! as List<Object?>,
          );
        } on QueryException {
          answer = {'error': r'Illuminate\Database\QueryException'};
        }
        if (id == 'count-grouped-ordered') {
          // The first group of the order for Laravel, of the database here.
          expect(outcome, {'value': 1});
          expect((answer as Map<String, Object?>)['value'], isIn([1, 2, 3]));
          return;
        }
        final expected = _outcomes.containsKey(id) ? _outcomes[id] : outcome;
        expect(
          jsonDecode(jsonEncode(answer)),
          expected,
          reason: 'Laravel: ${jsonEncode(outcome)}',
        );
      });
    }
  });
}
