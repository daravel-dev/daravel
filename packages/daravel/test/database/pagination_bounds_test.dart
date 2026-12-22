import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A model with the timestamp columns, for `latest()`.
final class Dated extends Model {
  static final ModelDefinition<Dated> definition = ModelDefinition<Dated>(
    table: 'dated',
    factory: Dated.new,
  );
  @override
  ModelDefinition<Dated> get modelDefinition => Dated.definition;
}

final class Item extends Model {
  static final ModelDefinition<Item> definition = ModelDefinition<Item>(
    table: 'items',
    factory: Item.new,
    timestamps: false,
    perPage: 3,
  );

  @override
  ModelDefinition<Item> get modelDefinition => Item.definition;
}

/// The same rows with `rank` left out of the JSON.
final class HiddenRank extends Model {
  static final ModelDefinition<HiddenRank> definition =
      ModelDefinition<HiddenRank>(
        table: 'items',
        factory: HiddenRank.new,
        timestamps: false,
        hidden: ['rank'],
      );

  @override
  ModelDefinition<HiddenRank> get modelDefinition => HiddenRank.definition;
}

/// Seven rows; `title` and `rank` hold NULL in some. By `title`, then
/// `id`, SQLite reads them (NULL first) as 1, 3, 5, 4, 7, 2, 6.
const _items = <Map<String, Object?>>[
  {'id': 1, 'title': null, 'rank': null},
  {'id': 2, 'title': 'b', 'rank': 20},
  {'id': 3, 'title': null, 'rank': 30},
  {'id': 4, 'title': 'a', 'rank': 40},
  {'id': 5, 'title': null, 'rank': 50},
  {'id': 6, 'title': 'c', 'rank': 60},
  {'id': 7, 'title': 'a', 'rank': 70},
];

Future<DatabaseManager> _database() async {
  final db = DatabaseManager(
    const DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {
        'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      },
    ),
  );
  await db.statement(
    'CREATE TABLE items ("id" INTEGER PRIMARY KEY, "title" TEXT, '
    '"rank" INTEGER)',
  );
  await db.table('items').insert(_items);
  return db;
}

/// What a database with typed columns raises for a statement: [code] is its
/// SQLSTATE, and its message quotes the text values bound to the statement,
/// as PostgreSQL's quotes the value it refused.
final class _Refusal implements Exception {
  const _Refusal(this.code, this.quoted);

  final String code;
  final String quoted;

  @override
  String toString() =>
      'ERROR $code: invalid input syntax for type integer: "$quoted"';
}

/// A database of [dialect] that fails a statement with the SQLSTATE
/// [failure] gives for it and answers every other one with one row. It
/// names its failures as the PostgreSQL driver names PostgreSQL's: a data
/// exception is the whole class 22, a refused value one of
/// [PostgresDriver.refusedValueCodes].
final class _TypedDriver
    implements DatabaseDriver, DataExceptionErrors, RefusedValueErrors {
  _TypedDriver(
    this.name, {
    String? Function(String sql, List<Object?> bindings)? failure,
    this.dialect = SqlDialect.postgres,
    this.rows = const [
      {'id': 1, 'title': 'a'},
    ],
  }) : failure = failure ?? _wordRefused;

  /// The rows every statement that does not fail answers with.
  final List<Map<String, Object?>> rows;

  /// The bindings of each statement, beside [statements].
  final List<List<Object?>> bindings = [];

  /// A statement bound to the word `refused` fails as a word for an integer
  /// column does (`22P02`).
  static String? _wordRefused(String sql, List<Object?> bindings) =>
      bindings.contains('refused') ? '22P02' : null;

  @override
  final String name;

  @override
  final SqlDialect dialect;

  final String? Function(String sql, List<Object?> bindings) failure;

  final List<String> statements = [];

  @override
  bool get isConnected => true;

  @override
  Future<void> connect() async {}

  @override
  Future<void> close() async {}

  @override
  bool isDataException(Object error) =>
      error is _Refusal && error.code.startsWith('22');

  @override
  bool isRefusedValue(Object error) =>
      error is _Refusal &&
      PostgresDriver.refusedValueCodes.contains(error.code);

  @override
  String? errorCode(Object error) => error is _Refusal ? error.code : null;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    statements.add(sql);
    this.bindings.add(List.of(bindings));
    final code = failure(sql, bindings);
    if (code != null) {
      throw _Refusal(code, bindings.whereType<String>().join(', '));
    }
    return [for (final row in rows) Map.of(row)];
  }

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    statements.add(sql);
    return 0;
  }

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      body(this);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A PostgreSQL-dialect database of one table, `times`, whose five rows are
/// a tenth of a second apart, read as the PostgreSQL driver gives a
/// `timestamp` column. It answers a statement ordered by `seen_at`: a bound
/// text is read as a timestamp, as the server reads one, and the last
/// binding is the limit.
final class _Timestamps extends _TypedDriver {
  _Timestamps(super.name);

  static final List<DateTime> _times = [
    for (var i = 0; i < 5; i++) DateTime.utc(2026, 1, 1, 10, 0, 0, i * 100),
  ];

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    statements.add(sql);
    this.bindings.add(List.of(bindings));
    final descending = sql.contains('ORDER BY "seen_at" DESC');
    var times = descending ? _times.reversed.toList() : _times;
    if (sql.contains('WHERE')) {
      final from = DateTime.parse(
        '${'${bindings.first}'.replaceFirst(' ', 'T')}Z',
      );
      times = [
        for (final time in times)
          if (descending ? time.isBefore(from) : time.isAfter(from)) time,
      ];
    }
    return [
      for (final time in times.take(bindings.last! as int))
        {
          'id': _times.indexOf(time) + 1,
          // PostgreSQL's text of a timestamp: no fraction when it is zero,
          // and no trailing zeros.
          'seen_at': DatabaseDateTime(
            time,
            '2026-01-01 10:00:00'
            '${time.millisecond == 0 ? '' : '.${time.millisecond ~/ 100}'}',
          ),
        },
    ];
  }
}

/// A manager of one connection, of the driver named [kind], to [driver]'s
/// database, logging to [log].
DatabaseManager _typed(
  _TypedDriver Function(String name) driver, {
  StringBuffer? log,
  String kind = 'pgsql',
}) => DatabaseManager(
  DatabaseConfig(
    defaultConnection: kind,
    connections: {kind: ConnectionConfig(driver: kind, database: 'x')},
  ),
  logger: log == null
      ? null
      : Logger(out: log, err: log, minimumLevel: LogLevel.warning),
  drivers: {kind: (name, _) => driver(name)},
);

/// The body of [page]'s response, decoded: the page as a client reads it,
/// each value written by the encoder of a response.
Object? _body(Responsable page) => jsonDecode(
  utf8.decode((page.toResponse(Request.fake()).body as BytesBody).bytes),
);

/// [json] as a `cursor` value: unpadded base64url, as Laravel encodes one.
String encoded(String json) =>
    base64Url.encode(utf8.encode(json)).replaceAll('=', '');

const _intMax = 0x7FFFFFFFFFFFFFFF;
const _intMin = -0x8000000000000000;

/// The page numbers of the pagination golden: for each row that reads the
/// page from the request (`paginate` and `simplePaginate` without a page
/// argument), the value of `page` in its query string (null without one)
/// and the `current_page` Laravel answered.
Map<String?, int> _measuredPages() {
  final golden = jsonDecode(
    File('test/conformance/fixtures/laravel_pagination_edges.json')
        .readAsStringSync(),
  ) as Map<String, Object?>;
  final pages = <String?, int>{};
  for (final row in (golden['rows']! as List<Object?>).cast<List<Object?>>()) {
    final page = (row[9]! as Map<String, Object?>)['page'];
    if (row[5] != null ||
        page is! Map<String, Object?> ||
        !page.containsKey('current_page')) {
      continue;
    }
    final query = row[6]! as Map<String, Object?>;
    final value = switch (query['page_encoded']) {
      final String encoded => Uri.decodeComponent(encoded),
      _ => query['page'] as String?,
    };
    final shown = page['current_page']! as int;
    if (pages.putIfAbsent(value, () => shown) != shown) {
      throw StateError('${row[0]}: two pages for ${jsonEncode(value)}');
    }
  }
  return pages;
}

void main() {
  late DatabaseManager db;
  late List<QueryExecuted> queries;

  setUp(() async {
    db = await _database();
    queries = [];
    db.listen(queries.add);
  });

  tearDown(() => db.closeAll());

  QueryBuilder items() => db.table('items');

  /// The bound `LIMIT` and `OFFSET` of [query]; `OFFSET` is null when the
  /// statement has none.
  (int, int?) limitAndOffset(QueryExecuted query) {
    final match = RegExp(r' LIMIT \?( OFFSET \?)?$').firstMatch(query.sql);
    expect(match, isNotNull, reason: 'no LIMIT in ${query.sql}');
    final bindings = query.bindings;
    return match!.group(1) == null
        ? (bindings.last! as int, null)
        : (bindings[bindings.length - 2]! as int, bindings.last! as int);
  }

  group('the offset of a page', () {
    test('is (page - 1) * perPage up to the bound, and the bound beyond', () {
      const max = Pagination.maxOffset;
      expect(max, 1 << 62);
      expect(Pagination.offset(1, 15), 0);
      expect(Pagination.offset(2, 15), 15);
      expect(Pagination.offset(1000000, 15), 14999985);
      // The last page below the bound, and the first one beyond it.
      expect(Pagination.offset(max ~/ 15 + 1, 15), (max ~/ 15) * 15);
      expect(Pagination.offset(max ~/ 15 + 2, 15), max);
      expect(Pagination.offset(max + 1, 1), max);
      expect(Pagination.offset(max + 2, 1), max);
      expect(Pagination.offset(_intMax, 15), max);
      expect(Pagination.offset(_intMax, 1), max);
      expect(Pagination.offset(_intMax, Pagination.maxPerPage), max);
    });

    test('is the bound where the product is a multiple of 2^64', () {
      // (page - 1) * perPage is 2^64 here: bounded before it is computed.
      expect(Pagination.offset((1 << 61) + 1, 8), Pagination.maxOffset);
      expect(Pagination.offset((1 << 62) + 1, 4), Pagination.maxOffset);
      expect(Pagination.offset((1 << 33) + 1, 1 << 31), Pagination.maxOffset);
    });

    test('is 0 for a page or a size below 1', () {
      for (final page in [1, 0, -1, -15, _intMin]) {
        expect(Pagination.offset(page, 15), 0, reason: 'page $page');
      }
      for (final perPage in [0, -1, -15, _intMin]) {
        expect(Pagination.offset(7, perPage), 0, reason: 'perPage $perPage');
      }
    });

    test('equals the exact product, or the bound, for any two numbers', () {
      final random = Random(20261130);
      int any() => switch (random.nextInt(6)) {
        0 => random.nextInt(100),
        1 => -random.nextInt(100),
        2 => 1 << random.nextInt(63),
        3 => _intMax - random.nextInt(100),
        4 => _intMin + random.nextInt(100),
        _ => (random.nextInt(1 << 31) << 32) | random.nextInt(1 << 31),
      };
      final max = BigInt.from(Pagination.maxOffset);
      for (var i = 0; i < 5000; i++) {
        final page = any();
        final perPage = any();
        final exact = page < 1 || perPage < 1
            ? BigInt.zero
            : (BigInt.from(page) - BigInt.one) * BigInt.from(perPage);
        expect(
          BigInt.from(Pagination.offset(page, perPage)),
          exact > max ? max : exact,
          reason: 'page $page of $perPage',
        );
      }
    });
  });

  group('the page number of a request', () {
    String chars(List<int> units) => String.fromCharCodes(units);
    final nul = chars([0x00]);
    final tab = chars([0x09]);
    final lineFeed = chars([0x0A]);
    final verticalTab = chars([0x0B]);
    final formFeed = chars([0x0C]);
    final carriageReturn = chars([0x0D]);
    final noBreakSpace = chars([0xA0]);
    final arabicIndicThree = chars([0x0663]);
    final fullWidthFive = chars([0xFF15]);
    const thirtyDigits = '123456789012345678901234567890';

    // Measured: `?page=<value>` (null: no `page`, or `page` as an array)
    // and the page the paginator showed, taken from the rows of
    // test/conformance/fixtures/laravel_pagination_edges.json, recorded
    // with Laravel 13.44.1 on PHP 8.4.28.
    late final measured = _measuredPages();

    // The integer PHP's FILTER_VALIDATE_INT makes of each measured value,
    // or null where it is none. The golden holds pages, not this integer:
    // which of "no integer" and "an integer below 1" lies behind a page 1
    // is read from php_filter_int and php_filter_parse_int of php-src
    // (branch PHP-8.4, ext/filter/logical_filters.c).
    final integersOfMeasured = <String, int?>{
      '': null,
      '1': 1,
      '2': 2,
      '0': 0,
      '-1': -1,
      'abc': null,
      '1.5': null,
      '1000000': 1000000,
      '9223372036854775807': _intMax,
      thirtyDigits: null,
      '0x10': null,
      '010': null,
      '+5': 5,
      ' 5': 5,
      '5 ': 5,
      '-0': 0,
      '1e2': null,
      '5.0': null,
      arabicIndicThree: null,
      '0b11': null,
      '0o7': null,
      '5_0': null,
      '${tab}5': 5,
      '5$tab': 5,
      '${lineFeed}5': 5,
      '5$lineFeed': 5,
      '${verticalTab}5': 5,
      '5$verticalTab': 5,
      '${carriageReturn}5': 5,
      '5$carriageReturn': 5,
      ' ${tab}5$carriageReturn$lineFeed': 5,
      '${nul}5': null,
      '5$nul': null,
      '${formFeed}5': null,
      '5$formFeed': null,
      '${noBreakSpace}5': null,
      fullWidthFive: null,
      '5 5': null,
      ' ': null,
      '+0': 0,
      '-5': -5,
      '+-5': null,
      '++5': null,
      '+': null,
      '-': null,
      '+05': null,
      '00': null,
      '9223372036854775808': null,
      '-9223372036854775808': _intMin,
    };

    // Not measured: values the golden does not hold, read from php-src
    // (php_filter_int, php_filter_parse_int, and PHP_FILTER_TRIM_DEFAULT of
    // ext/filter/filter_private.h) only.
    final integersFromTheSource = <String, int?>{
      // The dropped characters twice, on both sides of a negative number,
      // and alone.
      for (final space in [' ', tab, lineFeed, verticalTab, carriageReturn])
        '$space$space-5$space': -5,
      for (final space in [tab, lineFeed, verticalTab, carriageReturn])
        space: null,
      ' 0 ': 0,
      '$tab$lineFeed': null,
      // Other characters behind a number, and the dropped ones inside one.
      '5$noBreakSpace': null,
      '5${tab}5': null,
      '+ 5': null,
      '- 5': null,
      // Signs.
      '5': 5,
      '-+5': null,
      '--5': null,
      '5+': null,
      '5-': null,
      // Zeros.
      '+00': null,
      '-00': null,
      '05': null,
      '-05': null,
      // Within 64 bits.
      '+9223372036854775807': _intMax,
      '-9223372036854775809': null,
      '99999999999999999999': null,
      '-$thirtyDigits': null,
      '1${'0' * 100000}': null,
      // Other ways of writing a number, and what is none.
      '0X10': null,
      '5.': null,
      '.5': null,
      '1,000': null,
      '5a': null,
      'a5': null,
      'true': null,
    };

    test('is the one Laravel 13 shows (rows of the pagination golden)', () {
      expect(measured, hasLength(50));
      measured.forEach((value, page) {
        expect(Pagination.pageOf(value), page, reason: jsonEncode(value));
      });
    });

    test('the integer behind each measured page is the one PHP\'s '
        'FILTER_VALIDATE_INT makes (read from php-src)', () {
      expect(integersOfMeasured.keys.toSet(), {
        for (final value in measured.keys) ?value,
      });
      integersOfMeasured.forEach((value, integer) {
        expect(
          Pagination.filterValidateInt(value),
          integer,
          reason: jsonEncode(value),
        );
        // That integer from 1 on, otherwise 1, is the measured page.
        expect(
          integer != null && integer >= 1 ? integer : 1,
          measured[value],
          reason: jsonEncode(value),
        );
      });
    });

    test('values the golden does not hold are read as php-src reads them '
        '(not measured)', () {
      expect(
        integersFromTheSource.keys.toSet().intersection(measured.keys.toSet()),
        isEmpty,
      );
      integersFromTheSource.forEach((value, integer) {
        expect(
          Pagination.filterValidateInt(value),
          integer,
          reason: jsonEncode(value),
        );
        expect(
          Pagination.pageOf(value),
          integer != null && integer >= 1 ? integer : 1,
          reason: jsonEncode(value),
        );
      });
    });
  });

  group('the page size', () {
    test('is at least 1 and at most the largest size', () {
      expect(Pagination.maxPerPage, (1 << 31) - 1);
      expect(Pagination.pageSize(15), 15);
      expect(Pagination.pageSize(1), 1);
      expect(Pagination.pageSize(0), 1);
      expect(Pagination.pageSize(-5), 1);
      expect(Pagination.pageSize(_intMin), 1);
      expect(Pagination.pageSize(Pagination.maxPerPage), Pagination.maxPerPage);
      expect(
        Pagination.pageSize(Pagination.maxPerPage + 1),
        Pagination.maxPerPage,
      );
      expect(Pagination.pageSize(_intMax), Pagination.maxPerPage);
    });

    test('a paginator of size 0 has as many pages as rows', () {
      final page = LengthAwarePaginator<int>(
        items: const [],
        total: 3,
        perPage: 0,
        currentPage: 1,
      );
      expect(page.lastPage, 3);
      expect(_body(page), isA<Map<String, Object?>>());
      expect(
        LengthAwarePaginator<int>(
          items: const [],
          total: 3,
          perPage: -5,
          currentPage: 1,
        ).lastPage,
        3,
      );
    });
  });

  group('page numbers and sizes out of range', () {
    const pages = [
      null,
      1,
      2,
      3,
      0,
      -1,
      -15,
      4,
      1000000,
      (1 << 61) + 1,
      (1 << 62) + 1,
      _intMax - 1,
      _intMax,
      _intMin,
    ];
    const sizes = [
      15,
      1,
      2,
      7,
      8,
      0,
      -1,
      -5,
      1 << 31,
      Pagination.maxPerPage,
      1 << 62,
      _intMax - 1,
      _intMax,
      _intMin,
    ];

    test('paginate(): a positive LIMIT, an OFFSET within the bound', () async {
      for (final page in pages) {
        for (final perPage in sizes) {
          queries.clear();
          final reason = 'page $page of $perPage';
          final result = await items()
              .orderBy('id')
              .paginate(page: page, perPage: perPage, path: '/items');
          final (limit, offset) = limitAndOffset(
            queries.singleWhere((query) => !query.sql.contains('COUNT(')),
          );
          expect(
            limit,
            inInclusiveRange(1, Pagination.maxPerPage),
            reason: reason,
          );
          expect(
            offset,
            anyOf(isNull, inInclusiveRange(1, Pagination.maxOffset)),
            reason: reason,
          );
          expect(result.perPage, limit, reason: reason);
          expect(result.currentPage, greaterThanOrEqualTo(1), reason: reason);
          expect(result.total, 7, reason: reason);
          expect(result.items.length, lessThanOrEqualTo(7), reason: reason);
          expect(_body(result), isA<Map<String, Object?>>(), reason: reason);
        }
      }
    });

    test('simplePaginate(): a positive LIMIT, an OFFSET within the '
        'bound', () async {
      for (final page in pages) {
        for (final perPage in sizes) {
          queries.clear();
          final reason = 'page $page of $perPage';
          final result = await items()
              .orderBy('id')
              .simplePaginate(page: page, perPage: perPage, path: '/items');
          expect(queries, hasLength(1), reason: reason);
          final (limit, offset) = limitAndOffset(queries.last);
          expect(
            limit,
            inInclusiveRange(2, Pagination.maxPerPage + 1),
            reason: reason,
          );
          expect(
            offset,
            anyOf(isNull, inInclusiveRange(1, Pagination.maxOffset)),
            reason: reason,
          );
          expect(result.perPage, limit - 1, reason: reason);
          expect(result.currentPage, greaterThanOrEqualTo(1), reason: reason);
          expect(_body(result), isA<Map<String, Object?>>(), reason: reason);
        }
      }
    });

    test('cursorPaginate(): a positive LIMIT', () async {
      for (final perPage in sizes) {
        queries.clear();
        final result = await items()
            .orderBy('id')
            .cursorPaginate(perPage: perPage, path: '/items');
        final (limit, offset) = limitAndOffset(queries.last);
        expect(
          limit,
          inInclusiveRange(2, Pagination.maxPerPage + 1),
          reason: 'size $perPage',
        );
        expect(offset, isNull);
        expect(result.perPage, limit - 1);
        expect(_body(result), isA<Map<String, Object?>>());
      }
    });

    test('a page beyond the last one is empty, with the page asked for in '
        'its metadata', () async {
      // Each of these, times its page size, is a multiple of 2^64 or more.
      for (final (page, perPage) in [
        ((1 << 61) + 1, 8),
        ((1 << 62) + 1, 4),
        (_intMax, 15),
        (_intMax, 1),
      ]) {
        queries.clear();
        final reason = 'page $page of $perPage';
        final result = await items()
            .orderBy('id')
            .paginate(page: page, perPage: perPage, path: '/items');
        expect(limitAndOffset(queries.last), (
          perPage,
          Pagination.maxOffset,
        ), reason: reason);
        expect(result.items, isEmpty, reason: reason);
        expect(result.currentPage, page, reason: reason);
        expect(result.total, 7, reason: reason);
        expect(result.lastPage, (7 / perPage).ceil(), reason: reason);
        final json = result.toJson();
        expect(json['from'], isNull, reason: reason);
        expect(json['to'], isNull, reason: reason);
        expect(json['next_page_url'], isNull, reason: reason);
        expect(
          json['prev_page_url'],
          '/items?page=${page - 1}',
          reason: reason,
        );

        queries.clear();
        final simple = await items()
            .orderBy('id')
            .simplePaginate(page: page, perPage: perPage, path: '/items');
        expect(limitAndOffset(queries.last), (
          perPage + 1,
          Pagination.maxOffset,
        ), reason: reason);
        expect(simple.items, isEmpty, reason: reason);
        expect(simple.hasMorePages, isFalse, reason: reason);
        expect(simple.currentPage, page, reason: reason);
      }
    });

    test('a page of 0 reads the request (page 1 outside one), a negative '
        'one is page 1', () async {
      for (final page in [0, -1, -15, _intMin]) {
        final result = await items()
            .orderBy('id')
            .paginate(page: page, perPage: 2);
        expect(result.currentPage, 1, reason: 'page $page');
        expect(result.items.map((row) => row['id']), [1, 2]);
        final simple = await items()
            .orderBy('id')
            .simplePaginate(page: page, perPage: 2);
        expect(simple.currentPage, 1, reason: 'page $page');
        expect(simple.items.map((row) => row['id']), [1, 2]);
      }
    });

    test('a size below 1 is 1, a size beyond the largest is the '
        'largest', () async {
      for (final perPage in [0, -1, -5, _intMin]) {
        final result = await items().orderBy('id').paginate(perPage: perPage);
        expect(result.perPage, 1, reason: 'size $perPage');
        expect(result.items.map((row) => row['id']), [1]);
        expect(result.lastPage, 7);
        final simple = await items()
            .orderBy('id')
            .simplePaginate(perPage: perPage);
        expect(simple.perPage, 1);
        expect(simple.items.map((row) => row['id']), [1]);
        expect(simple.hasMorePages, isTrue);
        final cursor = await items()
            .orderBy('id')
            .cursorPaginate(perPage: perPage);
        expect(cursor.perPage, 1);
        expect(cursor.items.map((row) => row['id']), [1]);
        expect(cursor.nextCursor!.values, {'id': 1});
      }
      for (final perPage in [1 << 31, 1 << 62, _intMax]) {
        final result = await items().orderBy('id').paginate(perPage: perPage);
        expect(result.perPage, Pagination.maxPerPage, reason: 'size $perPage');
        expect(result.items, hasLength(7));
        expect(result.lastPage, 1);
        final simple = await items()
            .orderBy('id')
            .simplePaginate(perPage: perPage);
        expect(simple.perPage, Pagination.maxPerPage);
        expect(simple.items, hasLength(7));
        expect(simple.hasMorePages, isFalse);
        final cursor = await items()
            .orderBy('id')
            .cursorPaginate(perPage: perPage);
        expect(cursor.perPage, Pagination.maxPerPage);
        expect(cursor.items, hasLength(7));
        expect(cursor.nextCursor, isNull);
      }
    });

    test('a model: its own page size for 0, the same bounds', () async {
      ModelQuery<Item> models() => Item.definition.query(db: db).orderBy('id');
      final byDefault = await models().paginate(perPage: 0);
      expect(byDefault.perPage, 3);
      expect(byDefault.items, hasLength(3));
      expect((await models().simplePaginate(perPage: 0)).perPage, 3);
      expect((await models().cursorPaginate(perPage: 0)).perPage, 3);

      final one = await models().paginate(perPage: -5, page: -2);
      expect(one.perPage, 1);
      expect(one.currentPage, 1);
      expect(one.items, hasLength(1));
      expect((await models().simplePaginate(perPage: -5)).perPage, 1);
      expect((await models().cursorPaginate(perPage: -5)).perPage, 1);

      queries.clear();
      final beyond = await models().paginate(perPage: 8, page: (1 << 61) + 1);
      expect(limitAndOffset(queries.last), (8, Pagination.maxOffset));
      expect(beyond.items, isEmpty);
      expect(beyond.currentPage, (1 << 61) + 1);
      final simple = await models().simplePaginate(
        perPage: 8,
        page: (1 << 61) + 1,
      );
      expect(simple.items, isEmpty);
      expect(simple.currentPage, (1 << 61) + 1);
    });

    test('forPage(): the same bound', () async {
      queries.clear();
      expect(
        await items().orderBy('id').forPage((1 << 61) + 1, 8).get(),
        isEmpty,
      );
      expect(limitAndOffset(queries.last), (8, Pagination.maxOffset));
      expect(
        (await items().orderBy('id').forPage(2, 3).get()).map((r) => r['id']),
        [4, 5, 6],
      );
    });
  });

  group('reading a cursor', () {
    test('what is no cursor: no JSON object, no direction', () {
      for (final value in [
        null,
        '',
        '!!!',
        encoded('not json'),
        encoded('[1,2]'),
        encoded('5'),
        encoded('"x"'),
        encoded('null'),
        encoded('true'),
        encoded('{}'),
        encoded('{"id":2}'),
      ]) {
        expect(Cursor.decode(value), isNull, reason: '$value');
      }
    });

    test('the base64 is read strictly: a character outside the alphabet '
        'makes the value no cursor', () {
      final cursor = encoded('{"id":2,"_pointsToNextItems":true}');
      expect(Cursor.decode(cursor)!.values, {'id': 2});
      // Both alphabets and padding are read.
      expect(
        Cursor.decode(
          base64.encode(utf8.encode('{"a":"~~~>","_pointsToNextItems":true}')),
        ),
        isNotNull,
      );
      expect(
        Cursor.decode(
          base64Url.encode(utf8.encode('{"id":2,"_pointsToNextItems":true}')),
        ),
        isNotNull,
      );
      // PHP's base64_decode skips these; here they end the reading.
      final half = cursor.length ~/ 2;
      for (final inside in [' ', String.fromCharCode(0x0A), '!', '*', '.']) {
        final broken =
            '${cursor.substring(0, half)}$inside${cursor.substring(half)}';
        expect(Cursor.decode(broken), isNull, reason: jsonEncode(inside));
        expect(Cursor.decode('$cursor$inside'), isNull);
        expect(Cursor.decode('$inside$cursor'), isNull);
      }
    });

    test('the direction is the entry\'s truth in PHP', () {
      const next = {
        'true': true,
        '1': true,
        '-1': true,
        '0.5': true,
        '"yes"': true,
        '"false"': true,
        '"0.0"': true,
        '" "': true,
        '[0]': true,
        '{"a":null}': true,
        'false': false,
        '0': false,
        '0.0': false,
        '-0.0': false,
        '""': false,
        '"0"': false,
        'null': false,
        '[]': false,
        '{}': false,
      };
      next.forEach((value, pointsToNext) {
        final cursor = Cursor.decode(
          encoded('{"id":2,"_pointsToNextItems":$value}'),
        );
        expect(cursor, isNotNull, reason: value);
        expect(cursor!.pointsToNext, pointsToNext, reason: value);
        expect(cursor.values, {'id': 2}, reason: value);
      });
    });

    test('a cursor of a query holds a column value for each ordered '
        'column', () {
      const cursor = Cursor({'title': 'a', 'id': 4, 'extra': 9});
      expect(cursor.forColumns(['title', 'id']), same(cursor));
      expect(cursor.forColumns(['id']), same(cursor));
      expect(cursor.forColumns(['id', 'rank']), isNull);
      expect(cursor.forColumns(['posts.id']), isNull);
      for (final value in [null, 1, -1, 1.5, 'x', '', true, false]) {
        final scalar = Cursor({'id': value});
        expect(scalar.forColumns(['id']), same(scalar), reason: '$value');
      }
    });

    test('a cursor read from text holds, for each ordered column, a value '
        'a column holds; one built in code is taken as it is', () {
      // A list, a map, and a number beyond the range of a float.
      for (final json in ['[]', '[1,2]', '{}', '{"a":1}', '1e999', '-1e999']) {
        final read = Cursor.decode(
          encoded('{"id":$json,"title":"a","_pointsToNextItems":true}'),
        )!;
        expect(read.forColumns(['id']), isNull, reason: json);
        expect(read.forColumns(['id', 'title']), isNull, reason: json);
        // Another entry than the ordered ones is not looked at.
        expect(read.forColumns(['title']), same(read), reason: json);
      }
      for (final json in ['null', '1', '-1', '1.5', '"x"', '""', 'true']) {
        final read = Cursor.decode(
          encoded('{"id":$json,"_pointsToNextItems":true}'),
        )!;
        expect(read.forColumns(['id']), same(read), reason: json);
      }
      for (final value in <Object>[
        <Object?>[],
        [1, 2],
        Uint8List.fromList([1, 2]),
        <String, Object?>{},
        {'a': 1},
        double.infinity,
        double.negativeInfinity,
        double.nan,
        const Duration(seconds: 1),
      ]) {
        final built = Cursor({'id': value});
        expect(built.forColumns(['id']), same(built), reason: '$value');
        expect(built.forColumns(['id', 'rank']), isNull, reason: '$value');
      }
    });
  });

  group('cursorPaginate()', () {
    List<Object?> ids(CursorPaginator<Map<String, Object?>> page) => [
      for (final row in page.items) row['id'],
    ];

    /// The pages of [query] from the first one on, by its next cursors.
    Future<List<List<Object?>>> forward(
      QueryBuilder Function() query,
      int perPage,
    ) async {
      final pages = <List<Object?>>[];
      Cursor? cursor;
      do {
        // Through the encoded form, as a client sends it back.
        final page = await query().cursorPaginate(
          perPage: perPage,
          cursor: Cursor.decode(cursor?.encode()),
        );
        pages.add(ids(page));
        cursor = page.nextCursor;
      } while (cursor != null && pages.length < 20);
      return pages;
    }

    test('continues after a row whose ordered column holds NULL', () async {
      QueryBuilder query() => items().orderBy('title').orderBy('id');
      final first = await query().cursorPaginate(perPage: 2);
      expect(ids(first), [1, 3]);
      expect(first.nextCursor!.values, {'title': null, 'id': 3});

      final second = await query().cursorPaginate(
        perPage: 2,
        cursor: Cursor.decode(first.nextCursor!.encode()),
      );
      expect(ids(second), [5, 4]);
      expect(second.nextCursor!.values, {'title': 'a', 'id': 4});
      expect(second.previousCursor!.values, {'title': null, 'id': 5});

      expect(await forward(query, 2), [
        [1, 3],
        [5, 4],
        [7, 2],
        [6],
      ]);
      expect(await forward(query, 1), [
        for (final id in [1, 3, 5, 4, 7, 2, 6]) [id],
      ]);
    });

    test('returns before a row whose ordered column holds NULL', () async {
      QueryBuilder query() => items().orderBy('title').orderBy('id');
      // From the page [5, 4] back to [1, 3], then from [1, 3]: nothing.
      final back = await query().cursorPaginate(
        perPage: 2,
        cursor: const Cursor({'title': null, 'id': 5}, pointsToNext: false),
      );
      expect(ids(back), [1, 3]);
      expect(back.previousCursor, isNull);
      expect(back.nextCursor!.values, {'title': null, 'id': 3});
      final start = await query().cursorPaginate(
        perPage: 2,
        cursor: const Cursor({'title': null, 'id': 1}, pointsToNext: false),
      );
      expect(ids(start), isEmpty);
    });

    test('descending, NULL comes last: the rows after one that holds it '
        'are those that hold it too', () async {
      QueryBuilder query() => items().orderByDesc('title').orderBy('id');
      // c 6, b 2, a 4, a 7, then NULL 1, 3, 5.
      final first = await query().cursorPaginate(perPage: 5);
      expect(ids(first), [6, 2, 4, 7, 1]);
      expect(first.nextCursor!.values, {'title': null, 'id': 1});
      final second = await query().cursorPaginate(
        perPage: 5,
        cursor: Cursor.decode(first.nextCursor!.encode()),
      );
      expect(ids(second), [3, 5]);
      expect(second.nextCursor, isNull);
      final back = await query().cursorPaginate(
        perPage: 5,
        cursor: Cursor.decode(second.previousCursor!.encode()),
      );
      expect(ids(back), [6, 2, 4, 7, 1]);
    });

    test('descending, NULL comes last: a page that ends on a row with a '
        'value does not reach the rows that hold NULL', () async {
      QueryBuilder query() => items().orderByDesc('title').orderBy('id');
      // c 6, b 2, a 4, a 7, then NULL 1, 3, 5: with a page size below 5 the
      // last cursor holds a value, and no row with NULL is "below" it.
      expect(await forward(query, 1), [
        [6],
        [2],
        [4],
        [7],
      ]);
      expect(await forward(query, 2), [
        [6, 2],
        [4, 7],
      ]);
      expect(await forward(query, 3), [
        [6, 2, 4],
        [7],
      ]);
      // The first page saw a fifth row, so it issues a cursor; the page
      // after it is empty.
      expect(await forward(query, 4), [
        [6, 2, 4, 7],
        <Object?>[],
      ]);
      // From 5 on the first page ends on a row with NULL.
      expect(await forward(query, 5), [
        [6, 2, 4, 7, 1],
        [3, 5],
      ]);
      expect(await forward(query, 6), [
        [6, 2, 4, 7, 1, 3],
        [5],
      ]);
      // Ascending, NULL comes first, and every page size reads them all.
      for (var size = 1; size <= 7; size++) {
        expect(
          (await forward(
            () => items().orderBy('title').orderBy('id'),
            size,
          )).expand((page) => page),
          [1, 3, 5, 4, 7, 2, 6],
          reason: 'page size $size',
        );
      }
    });

    test('one column: the values follow NULL ascending, none follows it '
        'descending', () async {
      final ascending = await items()
          .orderBy('rank')
          .cursorPaginate(perPage: 2, cursor: const Cursor({'rank': null}));
      expect(ids(ascending), [2, 3]);
      queries.clear();
      final descending = await items()
          .orderByDesc('rank')
          .cursorPaginate(perPage: 2, cursor: const Cursor({'rank': null}));
      expect(ids(descending), isEmpty);
      expect(descending.nextCursor, isNull);
      expect(descending.previousCursor, isNull);
      expect(queries.single.sql, contains('WHERE (0 = 1)'));
      // Back from NULL, descending: the rows with a value.
      final back = await items()
          .orderByDesc('rank')
          .cursorPaginate(
            perPage: 2,
            cursor: const Cursor({'rank': null}, pointsToNext: false),
          );
      expect(ids(back), [3, 2]);
    });

    test('a cursor that is none of this query is read as no cursor', () async {
      QueryBuilder query() => items().orderBy('title').orderBy('id');
      final first = await query().cursorPaginate(perPage: 2, path: '/items');
      for (final cursor in [
        const Cursor({'id': 3}),
        const Cursor({'title': 'a'}),
        const Cursor({'name': 'a', 'rank': 3}),
        const Cursor(<String, Object?>{}),
        const Cursor({'title': 'a'}, pointsToNext: false),
        // Read from text: a list, a map, a number beyond a float's range.
        for (final json in [
          '{"title":["a"],"id":3}',
          '{"title":"a","id":{"x":3}}',
          '{"title":"a","id":[]}',
          '{"title":"a","id":1e999}',
          '{"title":-1e999,"id":3}',
        ])
          Cursor.decode(
            encoded(
              '${json.substring(0, json.length - 1)},'
              '"_pointsToNextItems":true}',
            ),
          )!,
      ]) {
        queries.clear();
        final page = await query().cursorPaginate(
          perPage: 2,
          cursor: cursor,
          path: '/items',
        );
        expect(page.toJson(), first.toJson(), reason: '${cursor.values}');
        expect(queries.single.sql, isNot(contains('WHERE')));
      }
    });

    test('a cursor built in code is bound as it is', () async {
      // A value a cursor read from text cannot hold: taken from a row and
      // passed on in code, it is the value the statement binds.
      final bytes = Uint8List.fromList([1, 2, 3]);
      for (final value in <Object>[
        bytes,
        const <int>[1, 2],
        const <String, Object?>{'a': 1},
        double.infinity,
        double.negativeInfinity,
        const Duration(seconds: 1),
      ]) {
        late _TypedDriver driver;
        final typed = _typed((name) => driver = _TypedDriver(name));
        await typed
            .table('items')
            .orderBy('title')
            .orderBy('id')
            .cursorPaginate(
              perPage: 2,
              cursor: Cursor({'title': value, 'id': 3}),
            );
        expect(driver.statements, hasLength(1));
        expect(driver.statements.single, contains('WHERE'));
        expect(driver.bindings.single, [
          same(value),
          same(value),
          3,
          3,
        ], reason: '${value.runtimeType}');
      }
    });

    test('other entries of a cursor are ignored', () async {
      final page = await items()
          .orderBy('id')
          .cursorPaginate(
            perPage: 2,
            cursor: const Cursor({
              'id': 2,
              'title': ['x'],
              'extra': 9,
            }),
          );
      expect(ids(page), [3, 4]);
    });

    test('the conditions are grouped as Laravel groups them', () async {
      await items()
          .where('rank', '>', 0)
          .orderBy('title')
          .orderByDesc('rank')
          .orderBy('id')
          .cursorPaginate(
            perPage: 2,
            cursor: const Cursor({'title': 'a', 'rank': 40, 'id': 4}),
          );
      expect(
        queries.last.sql,
        'SELECT * FROM "items" WHERE "rank" > ? AND ("title" > ? OR '
        '("title" = ? AND ("rank" < ? OR ("rank" = ? AND ("id" > ?))))) '
        'ORDER BY "title" ASC, "rank" DESC, "id" ASC LIMIT ?',
      );
      expect(queries.last.bindings, [0, 'a', 'a', 40, 40, 4, 3]);
    });

    test('without an order, or with a raw one, it is a StateError', () {
      expect(() => items().cursorPaginate(), throwsStateError);
      expect(
        () => items().orderByRaw('"id" + 1').cursorPaginate(),
        throwsStateError,
      );
      expect(
        () => items().orderBy(const RawExpression('"id" + 1')).cursorPaginate(),
        throwsStateError,
      );
    });

    group('an ordered column that is not a column of the rows', () {
      setUp(() async {
        await db.statement(
          'CREATE TABLE posts ("id" INTEGER PRIMARY KEY, "title" TEXT, '
          '"meta" TEXT)',
        );
        await db.table('posts').insert([
          for (var id = 1; id <= 9; id++)
            {'id': id, 'title': 't$id', 'meta': '{"rank":$id}'},
        ]);
      });

      QueryBuilder posts() => db.table('posts');

      // Each query, and the ordered column its rows do not hold.
      final queries = <String, (QueryBuilder Function(), String)>{
        'not selected': (() => posts().select(['title']).orderBy('id'), 'id'),
        'selected under another name': (
          () => posts().select(['id as k', 'title']).orderBy('id'),
          'id',
        ),
        'written in another case': (() => posts().orderBy('ID'), 'ID'),
        'qualified, in another case': (
          () => posts().orderBy('posts.ID'),
          'posts.ID',
        ),
        'the first of two, in another case': (
          () => posts().orderBy('Title').orderBy('id'),
          'Title',
        ),
        'a path into a JSON column': (
          () => posts().orderBy('meta->rank'),
          'meta->rank',
        ),
        'descending, in another case': (() => posts().orderByDesc('ID'), 'ID'),
        'descending, not selected': (
          () => posts().select(['title']).orderByDesc('id'),
          'id',
        ),
      };
      queries.forEach((name, entry) {
        final (query, column) = entry;
        test('$name: a page with rows is a StateError naming the column, '
            'whether or not it would issue a cursor', () async {
          final refused = throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              allOf(contains('[$column]'), contains('cursorPaginate()')),
            ),
          );
          // A page with a next cursor, the whole table on one page, and a
          // table of one row.
          await expectLater(query().cursorPaginate(perPage: 4), refused);
          await expectLater(query().cursorPaginate(perPage: 9), refused);
          await expectLater(query().cursorPaginate(perPage: 50), refused);
          await db.table('posts').where('id', '>', 1).delete();
          await expectLater(query().cursorPaginate(perPage: 4), refused);
          await expectLater(query().cursorPaginate(perPage: 1), refused);
          // Without a row there is nothing to tell: a page.
          await db.table('posts').delete();
          final empty = await query().cursorPaginate(perPage: 4);
          expect(empty.items, isEmpty);
          expect(empty.nextCursor, isNull);
          expect(empty.previousCursor, isNull);
        });
      });

      test('a column under its own name gives its cursor: qualified, by a '
          'table alias, and beside other columns', () async {
        for (final query in <QueryBuilder Function()>[
          () => posts().orderBy('id'),
          () => posts().orderBy('posts.id'),
          () => posts().from('posts', alias: 'p').orderBy('p.id'),
          () => posts().select(['title', 'id']).orderBy('id'),
          () => posts().select(['posts.id', 'title']).orderBy('posts.id'),
        ]) {
          final pages = <List<Object?>>[];
          Cursor? cursor;
          do {
            final page = await query().cursorPaginate(
              perPage: 4,
              cursor: Cursor.decode(cursor?.encode()),
            );
            pages.add([for (final row in page.items) row['id']]);
            cursor = page.nextCursor;
          } while (cursor != null && pages.length < 9);
          expect(pages, [
            [1, 2, 3, 4],
            [5, 6, 7, 8],
            [9],
          ]);
        }
      });

      test('a model: a select without the ordered column is the same '
          'StateError, a hidden one gives its cursor', () async {
        await expectLater(
          Item.definition
              .query(db: db)
              .select(['title'])
              .orderBy('id')
              .cursorPaginate(perPage: 2),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('[id]'),
            ),
          ),
        );
        final page = await HiddenRank.definition
            .query(db: db)
            .orderBy('rank')
            .orderBy('id')
            .cursorPaginate(perPage: 2);
        expect(page.items.first.toJson().keys, isNot(contains('rank')));
        expect(page.nextCursor!.values, {'rank': 20, 'id': 2});
        final next = await HiddenRank.definition
            .query(db: db)
            .orderBy('rank')
            .orderBy('id')
            .cursorPaginate(
              perPage: 2,
              cursor: Cursor.decode(page.nextCursor!.encode()),
            );
        expect(
          [for (final item in next.items) item.getAttr<int>('id')],
          [3, 4],
        );
      });
    });

    test('generated cursors, random JSON at each position: each is read '
        'as a page', () async {
      final random = Random(20261130);
      const keys = ['title', 'id', 'rank', '_pointsToNextItems', 'x', ''];
      final nul = String.fromCharCode(0);
      final words = [
        '',
        '0',
        'a',
        'b',
        'zz',
        '>',
        '=',
        'IS NULL',
        "' OR 1=1 --",
        '" OR ""="',
        '%',
        '?',
        r'$1',
        'null',
        'true',
        '9223372036854775808',
        '-1',
        '1e400',
        ' a ',
        String.fromCharCode(0xE9),
        nul,
        'a${nul}b',
        // A lone surrogate, and a right-to-left override.
        String.fromCharCode(0xD800),
        String.fromCharCode(0x202E),
      ];
      Object? value(int depth) => switch (random.nextInt(depth > 2 ? 8 : 11)) {
        0 => null,
        1 => random.nextBool(),
        2 => random.nextInt(9) - 1,
        3 => (random.nextInt(1 << 31) << 32) * (random.nextBool() ? 1 : -1),
        4 => random.nextDouble() * 10 - 5,
        5 => [1e308, -1e308, 5e-324, -0.0, 0.0][random.nextInt(5)],
        6 => words[random.nextInt(words.length)],
        7 => 'a' * (1 + random.nextInt(3000)),
        8 => [for (var i = random.nextInt(3); i > 0; i--) value(depth + 1)],
        9 => {
          for (var i = random.nextInt(3); i > 0; i--)
            keys[random.nextInt(keys.length)]: value(depth + 1),
        },
        _ => jsonDecode('[[[[]]]]'),
      };
      String json() => switch (random.nextInt(12)) {
        // A number no 64-bit integer or finite double holds.
        0 => '{"id":1e999,"title":-1e999,"_pointsToNextItems":true}',
        1 => '{"id":99999999999999999999999,"_pointsToNextItems":1}',
        // Anything at the top.
        2 => jsonEncode(value(0)),
        _ => jsonEncode({
          for (final key in keys)
            if (random.nextInt(4) > 0) key: value(0),
        }),
      };
      String encodedCursor() {
        final text = encoded(json());
        return switch (random.nextInt(10)) {
          0 => text.substring(0, random.nextInt(text.length + 1)),
          1 => '$text=',
          2 => text.split('').reversed.join(),
          _ => text,
        };
      }

      final queryOf = <QueryBuilder Function()>[
        () => items().orderBy('id'),
        () => items().orderByDesc('id'),
        () => items().orderBy('title').orderBy('id'),
        () => items().orderByDesc('title').orderByDesc('id'),
        () => items().orderBy('rank').orderByDesc('title').orderBy('id'),
        () => items().orderBy('items.title').orderBy('items.id'),
      ];
      final known = {for (final item in _items) item['id']};
      var withConditions = 0;
      for (var i = 0; i < 4000; i++) {
        final cursor = encodedCursor();
        final query = queryOf[random.nextInt(queryOf.length)];
        final perPage = random.nextInt(4) + 1;
        queries.clear();
        final CursorPaginator<Map<String, Object?>> page;
        try {
          page = await query().cursorPaginate(
            perPage: perPage,
            cursor: Cursor.decode(cursor),
            path: '/items',
          );
        } on Object catch (error) {
          fail('cursor $cursor: $error');
        }
        expect(page.items.length, lessThanOrEqualTo(perPage));
        expect(known.containsAll(ids(page)), isTrue);
        expect(_body(page), isA<Map<String, Object?>>());
        expect(queries, hasLength(1));
        if (queries.single.sql.contains('WHERE')) {
          withConditions++;
        }
      }
      // The run reaches the conditions, not only the first page.
      expect(withConditions, greaterThan(400));
    });
  });

  group('a cursor value whose text the database refuses', () {
    const reported = 'A cursor value the database refused';
    const afterId =
        r'SELECT * FROM "items" WHERE ("id" > $1) ORDER BY "id" ASC LIMIT $2';
    const firstPage = r'SELECT * FROM "items" ORDER BY "id" ASC LIMIT $1';

    test('is read as no cursor, with two statements and one line in the '
        'log', () async {
      late _TypedDriver driver;
      final log = StringBuffer();
      final typed = _typed((name) => driver = _TypedDriver(name), log: log);
      final page = await typed
          .table('items')
          .orderBy('id')
          .cursorPaginate(
            perPage: 2,
            cursor: const Cursor({'id': 'refused'}),
            path: '/items',
          );
      expect(page.items, [
        {'id': 1, 'title': 'a'},
      ]);
      expect(page.previousCursor, isNull);
      expect(driver.statements, [afterId, firstPage]);
      expect(reported.allMatches('$log'), hasLength(1), reason: '$log');
    });

    test('the line in the log names the connection, the code and the '
        'ordered columns, and nothing of the value', () async {
      // The database's message quotes the value it refused: a marker and
      // ten thousand characters, as a client can put into a cursor.
      const marker = 'zzz-marker';
      final value = '$marker${'v' * 10000}';
      final log = StringBuffer();
      final typed = _typed(
        (name) => _TypedDriver(
          name,
          failure: (_, bindings) => bindings.contains(value) ? '22P02' : null,
        ),
        log: log,
      );
      await typed
          .table('items')
          .orderBy('title')
          .orderByDesc('id')
          .cursorPaginate(
            perPage: 2,
            cursor: Cursor({'title': value, 'id': 3}),
          );
      final records = '$log'.trimRight().split('\n');
      expect(records, hasLength(1));
      // The record, after its time.
      expect(
        records.single,
        matches(
          RegExp(
            r'^\S+ \[WARNING\] A cursor value the database refused; the '
            r'first page was returned\. '
            r'\{"connection":"pgsql","code":"22P02","columns":"title, id"\}$',
          ),
        ),
      );
      expect('$log', isNot(contains(marker)));
      expect('$log', isNot(contains('vvv')));
      expect('$log', isNot(contains('invalid input syntax')));
      expect('$log', isNot(contains('SELECT')));
      expect(records.single.length, lessThan(200));
    });

    test('the code and the columns of that line are cut at a fixed '
        'length', () async {
      final log = StringBuffer();
      final typed = _typed((name) => _TypedDriver(name), log: log);
      await typed.reportRefusedCursorValue(
        QueryException('pgsql', 'SELECT 1', const [], _Refusal('C' * 500, '')),
        columns: ['a' * 300, 'b' * 300],
      );
      expect('$log', contains('"code":"${'C' * 32}..."'));
      expect('$log', contains('"columns":"${'a' * 256}..."'));
      expect('$log', isNot(contains('bbb')));
      expect('$log'.length, lessThan(500));
      // An error that is none of the database's has no code.
      log.clear();
      await typed.reportRefusedCursorValue(
        QueryException('pgsql', 'SELECT 1', const [], StateError('other')),
        columns: ['id'],
      );
      expect('$log', contains('"code":"unknown"'));
      expect('$log', isNot(contains('other')));
    });

    test('so is each code a value\'s text raises', () async {
      // A word for a number; a text that is no date, a date out of range,
      // a zone offset out of range, an interval out of range; a number too
      // large; a text outside the encoding, twice; a time zone name the
      // server does not know.
      const codes = [
        '22P02',
        '22007',
        '22008',
        '22009',
        '22015',
        '22003',
        '22021',
        '22P05',
        '22023',
      ];
      expect(PostgresDriver.refusedValueCodes, codes.toSet());
      for (final code in codes) {
        late _TypedDriver driver;
        final log = StringBuffer();
        final typed = _typed(
          (name) => driver = _TypedDriver(
            name,
            failure: (sql, _) => sql.contains('WHERE') ? code : null,
          ),
          log: log,
        );
        final page = await typed
            .table('items')
            .orderBy('id')
            .cursorPaginate(perPage: 2, cursor: const Cursor({'id': 7}));
        expect(page.items, hasLength(1), reason: code);
        expect(driver.statements, [afterId, firstPage], reason: code);
        expect(reported.allMatches('$log'), hasLength(1), reason: code);
        expect('$log', contains('"code":"$code"'), reason: code);
      }
    });

    test('an error of the query itself on a cursor page is thrown after '
        'one statement, and nothing is logged', () async {
      // Division by zero, a floating point exception, a logarithm's
      // argument, invalid JSON text, an array subscript, a string too
      // long, a substring error, the class without a condition, and an
      // error outside the class.
      for (final code in [
        '22012',
        '22P01',
        '2201E',
        '22032',
        '2202E',
        '22001',
        '22011',
        '22000',
        'XX000',
      ]) {
        late _TypedDriver driver;
        final log = StringBuffer();
        final typed = _typed(
          (name) => driver = _TypedDriver(
            name,
            failure: (sql, _) => sql.contains('WHERE') ? code : null,
          ),
          log: log,
        );
        await expectLater(
          typed
              .table('items')
              .orderBy('id')
              .cursorPaginate(perPage: 2, cursor: const Cursor({'id': 7})),
          throwsA(
            isA<QueryException>().having(
              (error) => '${error.previous}',
              'previous',
              startsWith('ERROR $code: '),
            ),
          ),
          reason: code,
        );
        expect(driver.statements, [afterId], reason: code);
        expect('$log', isEmpty, reason: code);
      }
    });

    test('a page read without a cursor that fails is thrown after one '
        'statement', () async {
      // No cursor, and a cursor that is none of the query: the failure is
      // the first page's own, whatever its code.
      for (final cursor in [
        null,
        const Cursor({'other': 1}),
      ]) {
        late _TypedDriver driver;
        final log = StringBuffer();
        final typed = _typed(
          (name) => driver = _TypedDriver(name, failure: (_, _) => '22P02'),
          log: log,
        );
        await expectLater(
          typed
              .table('items')
              .orderBy('id')
              .cursorPaginate(perPage: 2, cursor: cursor),
          throwsA(isA<QueryException>()),
        );
        expect(driver.statements, [firstPage]);
        expect('$log', isEmpty);
      }
    });

    test('a first page that fails after a refused cursor is thrown as its '
        'own failure', () async {
      late _TypedDriver driver;
      final typed = _typed(
        (name) => driver = _TypedDriver(
          name,
          failure: (sql, _) => sql.contains('WHERE') ? '22P02' : 'XX000',
        ),
      );
      await expectLater(
        typed
            .table('items')
            .orderBy('id')
            .cursorPaginate(perPage: 2, cursor: const Cursor({'id': 7})),
        throwsA(
          isA<QueryException>().having((error) => error.sql, 'sql', firstPage),
        ),
      );
      expect(driver.statements, [afterId, firstPage]);
    });

    test('PostgreSQL, inside a transaction: a cursor page is read in a '
        'savepoint, a page without a cursor is not', () async {
      late _TypedDriver driver;
      final typed = _typed((name) => driver = _TypedDriver(name));
      QueryBuilder items() => typed.table('items').orderBy('id');
      await typed.transaction(() async {
        driver.statements.clear();
        await items().cursorPaginate(cursor: const Cursor({'id': 7}));
        expect(driver.statements, [
          startsWith('SAVEPOINT '),
          afterId,
          startsWith('RELEASE SAVEPOINT '),
        ]);

        driver.statements.clear();
        final page = await items().cursorPaginate(
          cursor: const Cursor({'id': 'refused'}, pointsToNext: false),
        );
        expect(page.items, hasLength(1));
        expect(page.nextCursor, isNull);
        expect(driver.statements, [
          startsWith('SAVEPOINT '),
          r'SELECT * FROM "items" WHERE ("id" < $1) ORDER BY "id" DESC '
              r'LIMIT $2',
          startsWith('ROLLBACK TO SAVEPOINT '),
          firstPage,
        ]);

        driver.statements.clear();
        await items().cursorPaginate();
        expect(driver.statements, [firstPage]);
      });
    });

    test('PostgreSQL, outside a transaction: no savepoint', () async {
      late _TypedDriver driver;
      final typed = _typed((name) => driver = _TypedDriver(name));
      await typed
          .table('items')
          .orderBy('id')
          .cursorPaginate(cursor: const Cursor({'id': 7}));
      expect(driver.statements, [afterId]);
    });

    test('MySQL, inside a transaction: no savepoint, with or without a '
        'refusal', () async {
      late _TypedDriver driver;
      final typed = _typed(
        (name) => driver = _TypedDriver(name, dialect: SqlDialect.mysql),
        kind: 'mysql',
      );
      QueryBuilder items() => typed.table('items').orderBy('id');
      const after =
          'SELECT * FROM `items` WHERE (`id` > ?) ORDER BY `id` ASC LIMIT ?';
      await typed.transaction(() async {
        driver.statements.clear();
        await items().cursorPaginate(cursor: const Cursor({'id': 7}));
        expect(driver.statements, [after]);

        driver.statements.clear();
        await items().cursorPaginate(cursor: const Cursor({'id': 'refused'}));
        expect(driver.statements, [
          after,
          'SELECT * FROM `items` ORDER BY `id` ASC LIMIT ?',
        ]);
      });
    });

    test('SQLite, inside a transaction: no savepoint', () async {
      // A savepoint is a transaction of its own level to the manager.
      final levels = <String>[];
      db.listenTransactions((event) => levels.add('${event.runtimeType}'));
      await db.transaction(() async {
        queries.clear();
        levels.clear();
        final page = await items()
            .orderBy('id')
            .cursorPaginate(perPage: 2, cursor: const Cursor({'id': 2}));
        expect(page.items.map((row) => row['id']), [3, 4]);
        expect(
          [for (final query in queries) query.sql],
          ['SELECT * FROM "items" WHERE ("id" > ?) ORDER BY "id" ASC LIMIT ?'],
        );
        expect(levels, isEmpty);
      });
    });

    test('on PostgreSQL NULL sorts last: none follows it ascending, every '
        'value descending', () async {
      late _TypedDriver driver;
      final typed = _typed((name) => driver = _TypedDriver(name));
      await typed
          .table('items')
          .orderBy('title')
          .orderByDesc('id')
          .cursorPaginate(cursor: const Cursor({'title': null, 'id': null}));
      expect(
        driver.statements.single,
        r'SELECT * FROM "items" WHERE (("title" IS NULL AND ("id" IS NOT '
        r'NULL))) ORDER BY "title" ASC, "id" DESC LIMIT $1',
      );
    });
  });

  group('the values a cursor holds', () {
    /// The JSON a cursor is the base64 of.
    Object? written(Cursor cursor) => jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(cursor.encode()))),
    );

    /// A page of one row from a database whose rows hold [value] in `at`,
    /// then the page after it: the cursor, and what the second statement
    /// bound.
    Future<(Cursor, List<Object?>)> nextAfter(Object? value) async {
      late _TypedDriver driver;
      final typed = _typed(
        (name) => driver = _TypedDriver(
          name,
          rows: [
            {'id': 1, 'at': value},
            {'id': 2, 'at': value},
          ],
        ),
      );
      QueryBuilder query() => typed.table('items').orderBy('at').orderBy('id');
      final page = await query().cursorPaginate(perPage: 1);
      final cursor = page.nextCursor!;
      // As a client sends it back.
      await query().cursorPaginate(
        perPage: 1,
        cursor: Cursor.decode(cursor.encode()),
      );
      expect(
        driver.statements.last,
        r'SELECT * FROM "items" WHERE ("at" > $1 OR ("at" = $2 AND '
        r'("id" > $3))) ORDER BY "at" ASC, "id" ASC LIMIT $4',
      );
      return (cursor, driver.bindings.last);
    }

    test('a date of PostgreSQL is held as the database\'s text of it, '
        'fraction and offset included', () async {
      for (final text in [
        '2026-01-01 10:00:00',
        '2026-01-01 10:00:00.1',
        '2026-01-01 10:00:00.123456',
        '2026-01-01 10:00:00.123456+00',
        '2026-01-01',
      ]) {
        final date = DatabaseDateTime(
          DateTime.utc(2026, 1, 1, 10, 0, 0, 123, 456),
          text,
        );
        final (cursor, bound) = await nextAfter(date);
        expect(cursor.values, {'at': text, 'id': 1}, reason: text);
        expect(written(cursor), {
          'at': text,
          'id': 1,
          '_pointsToNextItems': true,
        }, reason: text);
        expect(bound, [text, text, 1, 2], reason: text);
      }
    });

    test('another date is held as the framework writes dates, with its '
        'fraction of a second when it has one', () async {
      // The fraction is written as PostgreSQL writes one: the microseconds
      // without trailing zeros, and nothing when it is zero.
      for (final (date, text) in [
        (DateTime.utc(2026, 1, 2, 3, 4, 5), '2026-01-02 03:04:05'),
        (
          DateTime.utc(2026, 1, 2, 3, 4, 5, 678, 901),
          '2026-01-02 03:04:05.678901',
        ),
        (DateTime.utc(2026, 1, 2, 3, 4, 5, 500), '2026-01-02 03:04:05.5'),
        (DateTime.utc(2026, 1, 2, 3, 4, 5, 0, 1), '2026-01-02 03:04:05.000001'),
        (DateTime.utc(2026, 1, 2, 3, 4, 5, 120), '2026-01-02 03:04:05.12'),
      ]) {
        final (cursor, bound) = await nextAfter(date);
        expect(cursor.values, {'at': text, 'id': 1});
        expect(written(cursor), {
          'at': text,
          'id': 1,
          '_pointsToNextItems': true,
        });
        expect(bound, [text, text, 1, 2]);
      }
      // A local time is written in UTC, as a binding is.
      final local = DateTime.fromMicrosecondsSinceEpoch(1767323045250000);
      final (inUtc, _) = await nextAfter(local);
      expect(inUtc.values['at'], '${formatDateTime(local)}.25');
    });

    test('a BigInt is held as its digits', () async {
      final number = BigInt.parse('18446744073709551615');
      final (cursor, bound) = await nextAfter(number);
      expect(cursor.values, {'at': '18446744073709551615', 'id': 1});
      expect(bound, ['18446744073709551615', '18446744073709551615', 1, 2]);
    });

    test('null, text, a bool, an integer and a float are held as they '
        'are', () async {
      for (final value in [null, 'a', '', true, false, 0, -7, 2.5]) {
        late _TypedDriver driver;
        final typed = _typed(
          (name) => driver = _TypedDriver(
            name,
            rows: [
              {'id': 1, 'at': value},
              {'id': 2, 'at': value},
            ],
          ),
        );
        final page = await typed
            .table('items')
            .orderBy('at')
            .orderBy('id')
            .cursorPaginate(perPage: 1);
        expect(page.nextCursor!.values, {'at': value, 'id': 1});
        expect(written(page.nextCursor!), {
          'at': value,
          'id': 1,
          '_pointsToNextItems': true,
        });
        expect(driver.statements, hasLength(1));
      }
    });

    test('a value a cursor cannot be written with: the page is read, the '
        'cursor holds the value and is bound in code as it is, and writing '
        'it is a StateError naming the column', () async {
      for (final value in <Object>[
        Uint8List.fromList([1, 2, 3]),
        <String, Object?>{'a': 1},
        <Object?>[1, 2],
        double.nan,
        double.infinity,
        const Duration(seconds: 1),
        Object(),
      ]) {
        final kind = '${value.runtimeType}';
        late _TypedDriver driver;
        final typed = _typed(
          (name) => driver = _TypedDriver(
            name,
            rows: [
              {'id': 1, 'at': value},
              {'id': 2, 'at': value},
            ],
          ),
        );
        QueryBuilder query() =>
            typed.table('items').orderBy('at').orderBy('id');
        // A page that issues no cursor is a page, and so is its body.
        final whole = await query().cursorPaginate();
        expect(whole.items, hasLength(2), reason: kind);
        expect(whole.nextCursor, isNull, reason: kind);
        expect(whole.toJson()['next_cursor'], isNull, reason: kind);

        // A page that issues one holds the row's value in it.
        final page = await query().cursorPaginate(perPage: 1);
        expect(page.items, hasLength(1), reason: kind);
        expect(page.nextCursor!.values['at'], same(value), reason: kind);
        // Passed on in code it is what the next statement binds.
        final next = await query().cursorPaginate(
          perPage: 1,
          cursor: page.nextCursor,
        );
        expect(driver.bindings.last, [
          same(value),
          same(value),
          1,
          2,
        ], reason: kind);
        expect(next.previousCursor!.values['at'], same(value), reason: kind);

        // Written for a client, it is the error that names the column.
        final refusal = throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('[at]'), contains('cannot be written')),
          ),
        );
        expect(() => page.nextCursor!.encode(), refusal, reason: kind);
        expect(page.toJson, refusal, reason: kind);
        expect(() => page.nextPageUrl, refusal, reason: kind);
        expect(() => page.toResponse(Request.fake()), refusal, reason: kind);
        expect(() => next.previousPageUrl, refusal, reason: kind);
      }
    });

    test('a model: the cursor is made from the row as the database gave '
        'it, before a cast', () async {
      final date = DatabaseDateTime(
        DateTime.utc(2026, 1, 1, 10, 0, 0, 500),
        '2026-01-01 10:00:00.5',
      );
      final typed = _typed(
        (name) => _TypedDriver(
          name,
          rows: [
            {'id': 2, 'created_at': date},
            {'id': 1, 'created_at': date},
          ],
        ),
      );
      final page = await Dated.definition
          .query(db: typed)
          .latest()
          .orderByDesc('id')
          .cursorPaginate(perPage: 1);
      expect(page.items.single.getAttr<DateTime>('created_at'), date.plain);
      expect(page.nextCursor!.values, {
        'created_at': '2026-01-01 10:00:00.5',
        'id': 2,
      });
      final body = _body(page)! as Map<String, Object?>;
      expect(body['next_cursor'], page.nextCursor!.encode());
      expect(body['data'], hasLength(1));
    });

    test('the response of a page whose rows hold a date of PostgreSQL '
        'writes the date as the database\'s text of it', () async {
      final date = DatabaseDateTime(
        DateTime.utc(2026, 1, 1, 10, 0, 0, 500),
        '2026-01-01 10:00:00.5',
      );
      final day = DatabaseDateTime(DateTime.utc(2000, 5, 15), '2000-05-15');
      final typed = _typed(
        (name) => _TypedDriver(
          name,
          rows: [
            {'id': 1, 'seen_at': date, 'born_on': day},
            {'id': 2, 'seen_at': date, 'born_on': day},
          ],
        ),
      );
      QueryBuilder query() => typed.table('items').orderBy('id');
      for (final page in <Responsable>[
        await query().cursorPaginate(perPage: 1),
        await query().simplePaginate(perPage: 1),
        await query().orderBy('seen_at').cursorPaginate(perPage: 1),
      ]) {
        final body = _body(page)! as Map<String, Object?>;
        final item = (body['data']! as List<Object?>).first;
        expect(item, {
          'id': 1,
          'seen_at': '2026-01-01 10:00:00.5',
          'born_on': '2000-05-15',
        });
      }
    });

    test('a cursor built in code encodes a date and a BigInt the same way, '
        'and writes numbers, text, booleans and null only', () {
      expect(
        written(
          Cursor({
            'at': DateTime.utc(2026, 1, 2, 3, 4, 5, 678),
            'whole': DateTime.utc(2026, 1, 2, 3, 4, 5),
            'pg': DatabaseDateTime(
              DateTime.utc(2026),
              '2026-01-01 00:00:00+00',
            ),
            'n': BigInt.from(10).pow(30),
            'id': 7,
          }),
        ),
        {
          'at': '2026-01-02 03:04:05.678',
          'whole': '2026-01-02 03:04:05',
          'pg': '2026-01-01 00:00:00+00',
          'n': '1${'0' * 30}',
          'id': 7,
          '_pointsToNextItems': true,
        },
      );
      // What would be read back as no value of a column, or not at all.
      for (final value in <Object>[
        double.nan,
        double.negativeInfinity,
        Uint8List.fromList([1, 2]),
        const <int>[1, 2],
        const <Object?>[],
        const <String, Object?>{'a': 1},
        const Duration(seconds: 1),
        Object(),
      ]) {
        expect(
          () => Cursor({'id': 1, 'at': value}).encode(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('A cursor cannot be written with the value of [at]'),
                isNot(contains('Instance of')),
              ),
            ),
          ),
          reason: '${value.runtimeType}',
        );
      }
    });

    test('rows a tenth of a second apart: a walk of one row a page reads '
        'each once', () async {
      for (final descending in [false, true]) {
        late _Timestamps driver;
        final typed = _typed((name) => driver = _Timestamps(name));
        QueryBuilder query() => typed
            .table('times')
            .orderBy('seen_at', descending ? 'desc' : 'asc');
        final seen = <Object?>[];
        final cursors = <Object?>[];
        var page = await query().cursorPaginate(perPage: 1);
        seen.addAll(page.items.map((row) => row['id']));
        while (page.nextCursor != null && seen.length < 12) {
          cursors.add(page.nextCursor!.values['seen_at']);
          page = await query().cursorPaginate(
            perPage: 1,
            cursor: Cursor.decode(page.nextCursor!.encode()),
          );
          seen.addAll(page.items.map((row) => row['id']));
        }
        expect(seen, descending ? [5, 4, 3, 2, 1] : [1, 2, 3, 4, 5]);
        expect(
          cursors,
          descending
              ? [
                  '2026-01-01 10:00:00.4',
                  '2026-01-01 10:00:00.3',
                  '2026-01-01 10:00:00.2',
                  '2026-01-01 10:00:00.1',
                ]
              : [
                  '2026-01-01 10:00:00',
                  '2026-01-01 10:00:00.1',
                  '2026-01-01 10:00:00.2',
                  '2026-01-01 10:00:00.3',
                ],
        );
        expect(driver.statements, hasLength(5));
      }
    });
  });
}
