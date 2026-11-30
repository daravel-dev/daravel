import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';

import 'conformance_app.dart' show Post;

/// The grammars a row of the golden is recorded with, by the name of the
/// Daravel connection that compiles the same dialect.
const edgeGrammars = <String, SqlDialect>{
  'mysql': SqlDialect.mysql,
  'pgsql': SqlDialect.postgres,
  'sqlite': SqlDialect.sqlite,
};

/// One row of `fixtures/laravel_pagination_edges*.json`: a paginator call,
/// the request it reads and the rows the database answers with, then what
/// Laravel made of it.
///
/// `[id, api, method, orders, perPage, page, query, answers, sql, outcome]`:
/// - `api` is `builder` (`DB::table('posts')`) or `model` (an Eloquent
///   model of `posts`), `method` the paginator method;
/// - `orders` are the `orderBy` calls, `[column, direction]` each;
/// - `perPage` and `page` are the arguments the code passes, `null` for
///   none;
/// - `query` is the request's query string: `page` as written, `cursor`
///   as the text that is base64-encoded (a backtick stands for a double
///   quote), `cursor_raw` as the value itself;
/// - `answers` are the rows of each statement, in order;
/// - `sql` is, per grammar, the statements Laravel ran, `[sql, bindings]`
///   each;
/// - `outcome` is `{"page": toArray()}` or `{"error": [class, message]}`.
final class EdgeCase {
  EdgeCase(List<Object?> row)
    : id = row[0]! as String,
      api = row[1]! as String,
      method = row[2]! as String,
      orders = [
        for (final order in row[3]! as List<Object?>)
          (
            (order! as List<Object?>)[0]! as String,
            (order as List<Object?>)[1]! as String,
          ),
      ],
      perPage = row[4] as int?,
      page = row[5] as int?,
      query = (row[6]! as Map<String, Object?>).cast<String, String>(),
      answers = [
        for (final answer in row[7]! as List<Object?>)
          [
            for (final item in answer! as List<Object?>)
              item! as Map<String, Object?>,
          ],
      ],
      sql = row.length > 8 ? row[8]! as Map<String, Object?> : const {},
      outcome = row.length > 9 ? row[9]! as Map<String, Object?> : const {};

  final String id;
  final String api;
  final String method;
  final List<(String, String)> orders;
  final int? perPage;
  final int? page;
  final Map<String, String> query;
  final List<List<Map<String, Object?>>> answers;
  final Map<String, Object?> sql;
  final Map<String, Object?> outcome;

  /// The query string of the request, as the generator builds it.
  String get queryString => [
    for (final MapEntry(:key, :value) in query.entries)
      switch (key) {
        'cursor' => 'cursor=${encodeCursorText(value)}',
        'cursor_raw' => 'cursor=${Uri.encodeComponent(value)}',
        _ => '$key=${Uri.encodeComponent(value)}',
      },
  ].join('&');

  /// Laravel's statements with [grammar], in the common form.
  List<(String, List<Object?>)> laravelStatements(String grammar) => [
    for (final statement in sql[grammar]! as List<Object?>)
      laravelForm(
        (statement! as List<Object?>)[0]! as String,
        (statement as List<Object?>)[1]! as List<Object?>,
      ),
  ];
}

/// A cursor text of a row as the `cursor` query value: its backticks are
/// double quotes, and it is base64url-encoded without padding, as
/// Laravel's `Cursor::encode()` writes one.
String encodeCursorText(String text) => base64Url
    .encode(utf8.encode(text.replaceAll('`', '"')))
    .replaceAll('=', '');

/// A statement of Laravel in the form both frameworks are compared in:
/// Laravel writes `offset 0` where Daravel writes no offset.
(String, List<Object?>) laravelForm(String sql, List<Object?> bindings) => (
  sql.endsWith(' offset 0') ? sql.substring(0, sql.length - 9) : sql,
  bindings,
);

/// A statement of Daravel in the form both frameworks are compared in.
/// Daravel writes keywords in upper case, quotes the `aggregate` alias,
/// numbers PostgreSQL's placeholders and binds `LIMIT` and `OFFSET`;
/// Laravel writes them in lower case, unquoted, as `?`, and with the
/// numbers in the statement. Nothing else is touched: the conditions, their
/// order, their brackets and their bindings are compared as written.
(String, List<Object?>) daravelForm(String sql, List<Object?> bindings) {
  final values = List<Object?>.of(bindings);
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
  var result = text.toString().replaceAll(
    RegExp('count\\(\\*\\) as ["`]aggregate["`]'),
    'count(*) as aggregate',
  );
  if (result.endsWith(' offset ?')) {
    final offset = values.removeLast();
    result = '${result.substring(0, result.length - 1)}$offset';
  }
  final limit = RegExp(r' limit \?( offset \d+)?$').firstMatch(result);
  if (limit != null) {
    result =
        '${result.substring(0, limit.start)} limit ${values.removeLast()}'
        '${limit.group(1) ?? ''}';
  }
  return (result, values);
}

/// A database that records each statement and answers with the rows of
/// the row being run: no table is read, as in the generator.
final class RecordingDriver implements DatabaseDriver {
  RecordingDriver(this.name, this.dialect);

  @override
  final String name;

  @override
  final SqlDialect dialect;

  /// The statements run since the last [expect].
  final List<(String, List<Object?>)> statements = [];
  List<List<Map<String, Object?>>> _answers = const [];

  /// Starts a row: nothing recorded, [answers] to give.
  void expect(List<List<Map<String, Object?>>> answers) {
    statements.clear();
    _answers = List.of(answers);
  }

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
    statements.add((sql, List<Object?>.of(bindings)));
    if (_answers.isEmpty) {
      return [];
    }
    return [for (final row in _answers.removeAt(0)) Map.of(row)];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An application whose only route, `GET /api/posts`, runs the paginator
/// call of [current] against a [RecordingDriver] of [connection]'s dialect.
final class EdgeApp {
  EdgeApp._(this.connection, this.driver, this.app) : client = TestClient(app);

  final String connection;
  final RecordingDriver driver;
  final Application app;
  final TestClient client;

  /// The row the route runs.
  static EdgeCase? current;

  static Future<EdgeApp> boot(String connection) async {
    final driver = RecordingDriver(connection, edgeGrammars[connection]!);
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(<String, String>{
          'APP_ENV': 'testing',
          'APP_DEBUG': 'false',
          'APP_KEY': 'base64:${'A' * 43}=',
          'DB_CONNECTION': connection,
          'DB_DATABASE': 'edges',
        })
        .withDatabaseDriver(connection, (_, _) => driver)
        .withRouting(
          apiPrefix: '/api',
          api: (r) => r.get('/posts', (_) => _paginate(current!)),
        )
        .create();
    await app.boot();
    return EdgeApp._(connection, driver, app);
  }

  static Future<Object> _paginate(EdgeCase edge) {
    final perPage = edge.perPage;
    if (edge.api == 'model') {
      final query = Post.definition.query();
      for (final (column, direction) in edge.orders) {
        query.orderBy(column, direction);
      }
      return switch (edge.method) {
        'paginate' => query.paginate(page: edge.page, perPage: perPage),
        'simplePaginate' => query.simplePaginate(
          page: edge.page,
          perPage: perPage,
        ),
        _ => query.cursorPaginate(perPage: perPage),
      };
    }
    final query = DB.table('posts');
    for (final (column, direction) in edge.orders) {
      query.orderBy(column, direction);
    }
    return switch (edge.method) {
      'paginate' =>
        perPage == null
            ? query.paginate(page: edge.page)
            : query.paginate(page: edge.page, perPage: perPage),
      'simplePaginate' =>
        perPage == null
            ? query.simplePaginate(page: edge.page)
            : query.simplePaginate(page: edge.page, perPage: perPage),
      _ =>
        perPage == null
            ? query.cursorPaginate()
            : query.cursorPaginate(perPage: perPage),
    };
  }

  /// Runs [edge] through the route: the statements in the common form, the
  /// status and the body.
  Future<(List<(String, List<Object?>)>, int, Object?)> run(
    EdgeCase edge,
  ) async {
    current = edge;
    driver.expect(edge.answers);
    final query = edge.queryString;
    final response = await client.get(
      '/api/posts${query.isEmpty ? '' : '?$query'}',
    );
    return (
      [
        for (final (sql, bindings) in driver.statements)
          daravelForm(sql, bindings),
      ],
      response.status,
      jsonDecode(response.body),
    );
  }

  Future<void> close() => app.shutdown();
}

const _nullInCursor =
    'Laravel raises InvalidArgumentException ("Illegal operator and value '
    'combination.") for a cursor that holds null; Daravel continues after '
    'the rows that hold NULL, in the order the database sorts it';
const _columnMissing =
    'Laravel raises UnexpectedValueException ("Unable to find parameter") '
    'for a cursor without a value for an ordered column; Daravel reads it '
    'as no cursor';
const _listOrMap =
    'Laravel compares the column with the first leaf of a list or a map '
    '(false for an empty one); Daravel reads such a cursor as no cursor';
const _offsetBeyond =
    'Laravel computes the offset in floating point, beyond 64 bits here, '
    'and reads it back as 0; Daravel\'s offset is Pagination.maxOffset';
const _sizeBelowOne =
    'Laravel takes the size as it is (LIMIT 0 for 0, no LIMIT for a '
    'negative one); Daravel reads a size below 1 as 1';
const _sizeBeyond =
    'Laravel takes the size as it is (and adds 1 to it beyond 64 bits); '
    'Daravel reads a size beyond Pagination.maxPerPage as that size';

/// The rows where Daravel answers differently from Laravel by design, each
/// with the reason; `fixtures/daravel_pagination_edges.json` holds what
/// Daravel answers for them.
const knownDifferences = <String, String>{
  'builder-paginate-page-9223372036854775807': _offsetBeyond,
  'builder-simplePaginate-page-9223372036854775807': _offsetBeyond,
  'model-paginate-page-9223372036854775807': _offsetBeyond,
  'builder-paginate-per-page-0': _sizeBelowOne,
  'builder-paginate-per-page--5': _sizeBelowOne,
  'builder-paginate-per-page-largest': _sizeBeyond,
  'builder-simplePaginate-per-page-0': _sizeBelowOne,
  'builder-simplePaginate-per-page--5': _sizeBelowOne,
  'builder-simplePaginate-per-page-largest': _sizeBeyond,
  'builder-cursorPaginate-per-page-0': _sizeBelowOne,
  'builder-cursorPaginate-per-page--5': _sizeBelowOne,
  'builder-cursorPaginate-per-page-largest': _sizeBeyond,
  'model-paginate-per-page--5': _sizeBelowOne,
  'builder-cursor-null-value': _nullInCursor,
  'builder-cursor-null-value-previous': _nullInCursor,
  'builder-cursor-missing-column': _columnMissing,
  'builder-cursor-list-value': _listOrMap,
  'builder-cursor-empty-list-value': _listOrMap,
  'builder-cursor-map-value': _listOrMap,
  'builder-cursor-two-null-first': _nullInCursor,
  'builder-cursor-two-null-first-previous': _nullInCursor,
  'builder-cursor-two-null-second': _nullInCursor,
  'builder-cursor-two-null-both': _nullInCursor,
  'builder-cursor-two-missing-second': _columnMissing,
  'builder-cursor-two-missing-first': _columnMissing,
  'builder-cursor-two-list-second': _listOrMap,
  'model-cursor-null-value': _nullInCursor,
  'model-cursor-missing-column': _columnMissing,
  'model-cursor-list-value': _listOrMap,
  'model-cursor-two-null-first': _nullInCursor,
};
