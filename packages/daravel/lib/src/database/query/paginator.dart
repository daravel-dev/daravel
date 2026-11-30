import 'dart:convert';

import 'package:meta/meta.dart';

import '../../foundation/clock.dart';
import '../../foundation/slashes.dart';
import '../../foundation/config.dart';
import '../../foundation/container.dart';
import '../../foundation/locale.dart';
import '../../foundation/php.dart';
import '../../http/request.dart';
import '../../http/response.dart';
import '../orm/casts.dart' show formatDateTime;

/// Resolves pagination input from the current request, like Laravel's
/// `PaginationState` (path from `$request->url()`). The page and the cursor
/// are read from the query string only; Laravel reads them from
/// `$request->input()`, which also holds the body, after the application's
/// middleware. Outside a request it falls back to page 1 and `/`.
abstract final class Pagination {
  static Request? _request() {
    try {
      return Container.current.currentScope?.get<Request>();
    } on StateError {
      return null;
    }
  }

  /// The largest number of rows a page skips (`2^62`): the `OFFSET` of a
  /// page further on than this is this number, a 64-bit integer on every
  /// database. In `paginate()` and `simplePaginate()`, whose page size is
  /// at most [maxPerPage], the sum of `LIMIT` and `OFFSET` is one too.
  /// `QueryBuilder.forPage` bounds its offset by this number and takes its
  /// page size as it is. The page number a paginator reports is the one
  /// asked for.
  static const int maxOffset = 0x4000000000000000;

  /// The largest page size (`2^31 - 1`); a larger one is read as this.
  static const int maxPerPage = 0x7FFFFFFF;

  /// `?page=` of the current request's query string, read by the rule
  /// Laravel's `PaginationState` applies to its input ([pageOf]): 1 when it
  /// is missing or no page number.
  static int resolvePage([String pageName = 'page']) =>
      pageOf(_request()?.query[pageName]);

  /// The page number a query value stands for: the value when PHP's
  /// `FILTER_VALIDATE_INT` reads it as an integer ([filterValidateInt]) of
  /// at least 1, otherwise 1.
  @internal
  static int pageOf(String? value) {
    final page = value == null ? null : filterValidateInt(value);
    return page != null && page >= 1 ? page : 1;
  }

  /// [value] as PHP's `filter_var($value, FILTER_VALIDATE_INT)` reads it
  /// (`php_filter_int` of ext/filter/logical_filters.c), or null where that
  /// is `false`.
  ///
  /// Spaces, tabs, line feeds, carriage returns and vertical tabs around
  /// the value are dropped. What is left is an optional `+` or `-` and then
  /// `0` or digits that do not start with 0, within 64 bits: `010`, `0x10`,
  /// `1e2`, `5.0`, `5_0`, a digit of another script and the empty value are
  /// no integer.
  @internal
  static int? filterValidateInt(String value) {
    var start = 0;
    var end = value.length;
    while (start < end && _trimmed(value.codeUnitAt(start))) {
      start++;
    }
    while (end > start && _trimmed(value.codeUnitAt(end - 1))) {
      end--;
    }
    final sign =
        start < end && const [0x2B, 0x2D].contains(value.codeUnitAt(start));
    final digits = start + (sign ? 1 : 0);
    // No digit, a leading zero, or more digits than a 64-bit integer has.
    if (digits == end ||
        end - digits > 19 ||
        (value.codeUnitAt(digits) == 0x30 && end - digits > 1)) {
      return null;
    }
    for (var i = digits; i < end; i++) {
      final unit = value.codeUnitAt(i);
      if (unit < 0x30 || unit > 0x39) {
        return null;
      }
    }
    // Null beyond 64 bits.
    return int.tryParse(value.substring(start, end));
  }

  /// PHP's `PHP_FILTER_TRIM_DEFAULT`: space, tab, line feed, vertical tab
  /// and carriage return.
  static bool _trimmed(int unit) =>
      unit == 0x20 || (unit >= 0x09 && unit <= 0x0B) || unit == 0x0D;

  /// The page a paginator shows: [page] when it is given and not 0,
  /// otherwise the request's `?page=` ([resolvePage]), as Laravel's
  /// `$page ?: Paginator::resolveCurrentPage()`; a number below 1 is page 1.
  @internal
  static int pageNumber(int? page, [String pageName = 'page']) {
    final asked = page == null || page == 0 ? resolvePage(pageName) : page;
    return asked < 1 ? 1 : asked;
  }

  /// [perPage] as a page size: at least 1 and at most [maxPerPage], so a
  /// paginator's `LIMIT` is always a positive number.
  @internal
  static int pageSize(int perPage) => perPage < 1
      ? 1
      : perPage > maxPerPage
      ? maxPerPage
      : perPage;

  /// The rows before page [page] of [perPage] rows, `(page - 1) * perPage`:
  /// 0 for a page or a size below 1, and never more than [maxOffset]. The
  /// page is compared with the last one below that bound before the two
  /// numbers are multiplied, so the product is never beyond 64 bits.
  @internal
  static int offset(int page, int perPage) {
    if (page <= 1 || perPage < 1) {
      return 0;
    }
    final before = page - 1;
    return before > maxOffset ~/ perPage ? maxOffset : before * perPage;
  }

  /// Absolute URL of the current request without query string.
  static String resolvePath() => _request()?.url ?? '/';

  /// Query parameters of the current request (for `withQueryString()`).
  static Map<String, String> resolveQuery() =>
      _request()?.query ?? const <String, String>{};

  /// `?cursor=` of the current request's query string ([Cursor.decode]).
  static Cursor? resolveCursor([String cursorName = 'cursor']) =>
      Cursor.decode(_request()?.query[cursorName]);
}

/// Base of the three paginators: path, extra query parameters and the
/// Laravel URL format (`path?query&page=N`, RFC 3986 encoding).
abstract base class _UrlPaginator {
  _UrlPaginator({required String path, required this.query})
    : path = path != '/' ? trimTrailingSlashes(path) : path;

  /// Base URL of the paginated resource (Laravel `path()`).
  final String path;

  /// Query parameters appended to every page URL (`appends()`,
  /// `withQueryString()`).
  final Map<String, String> query;

  String _build(Map<String, String> parameters) =>
      '$path${path.contains('?') ? '&' : '?'}${rfc3986Query(parameters)}';
}

/// `paginate()` result. Serializes exactly like Laravel's
/// `LengthAwarePaginator` (key order, `links` with `page`, URL window).
final class LengthAwarePaginator<T> extends _UrlPaginator
    implements JsonSerializable, Responsable {
  /// A page of [items] out of [total], as Laravel's `LengthAwarePaginator`;
  /// `toJson` writes Laravel's paginator JSON with links.
  LengthAwarePaginator({
    required this.items,
    required this.total,
    required this.perPage,
    required this.currentPage,
    super.path = '/',
    this.pageName = 'page',
    super.query = const <String, String>{},
    this.onEachSide = 3,
  });

  /// The models or rows of this page.
  final List<T> items;

  /// The number of matching rows on every page.
  final int total;

  /// The rows per page.
  final int perPage;

  /// The page number, from 1.
  final int currentPage;

  /// The query parameter holding the page number (`page`).
  final String pageName;

  /// Pages shown on each side of the current one in [links].
  final int onEachSide;

  /// The number of the last page, at least 1; a [perPage] below 1 counts
  /// as 1, as in Laravel.
  int get lastPage {
    final pages = (total / (perPage < 1 ? 1 : perPage)).ceil();
    return pages < 1 ? 1 : pages;
  }

  /// The position of this page's first row, from 1, or null when empty.
  int? get from => items.isEmpty ? null : (currentPage - 1) * perPage + 1;

  /// The position of this page's last row, or null when empty.
  int? get to =>
      items.isEmpty ? null : (currentPage - 1) * perPage + items.length;

  /// Whether a page follows this one.
  bool get hasMorePages => currentPage < lastPage;

  /// Whether this is the first page.
  bool get onFirstPage => currentPage <= 1;

  /// The URL of page [page], keeping the other query parameters.
  String url(int page) =>
      _build(<String, String>{...query, pageName: '${page < 1 ? 1 : page}'});

  /// The URL of the next page, or null on the last.
  String? get nextPageUrl => hasMorePages ? url(currentPage + 1) : null;

  /// The URL of the previous page, or null on the first.
  String? get previousPageUrl => currentPage > 1 ? url(currentPage - 1) : null;

  /// Laravel's `linkCollection()`: previous, the `UrlWindow` pages with
  /// `...` separators, next. Laravel 12 added the `page` key.
  List<Map<String, Object?>> get links {
    final withPage = currentLaravelCompat() >= 12;
    return <Map<String, Object?>>[
      {
        'url': previousPageUrl,
        'label': translationLine('pagination.previous') ?? '&laquo; Previous',
        if (withPage) 'page': currentPage > 1 ? currentPage - 1 : null,
        'active': false,
      },
      for (final page in urlWindow(currentPage, lastPage, onEachSide))
        if (page == null)
          {'url': null, 'label': '...', 'active': false}
        else
          {
            'url': url(page),
            'label': '$page',
            if (withPage) 'page': page,
            'active': page == currentPage,
          },
      {
        'url': nextPageUrl,
        'label': translationLine('pagination.next') ?? 'Next &raquo;',
        if (withPage) 'page': hasMorePages ? currentPage + 1 : null,
        'active': false,
      },
    ];
  }

  /// Keeps the current request's query string in page URLs.
  LengthAwarePaginator<T> withQueryString() =>
      appends(Pagination.resolveQuery());

  /// Adds [parameters] to every page URL.
  LengthAwarePaginator<T> appends(Map<String, String> parameters) =>
      LengthAwarePaginator<T>(
        items: items,
        total: total,
        perPage: perPage,
        currentPage: currentPage,
        path: path,
        pageName: pageName,
        query: <String, String>{...query, ...parameters}..remove(pageName),
        onEachSide: onEachSide,
      );

  /// Maps the items, keeping pagination metadata.
  LengthAwarePaginator<R> map<R>(R Function(T item) transform) =>
      LengthAwarePaginator<R>(
        items: items.map(transform).toList(),
        total: total,
        perPage: perPage,
        currentPage: currentPage,
        path: path,
        pageName: pageName,
        query: query,
        onEachSide: onEachSide,
      );

  @override
  Map<String, Object?> toJson() => {
    'current_page': currentPage,
    'data': items,
    'first_page_url': url(1),
    'from': from,
    'last_page': lastPage,
    'last_page_url': url(lastPage),
    'links': links,
    'next_page_url': nextPageUrl,
    'path': path,
    'per_page': perPage,
    'prev_page_url': previousPageUrl,
    'to': to,
    'total': total,
  };

  @override
  Response toResponse(Request request) => Response.json(toJson());
}

/// Laravel's `UrlWindow`: all pages when there are fewer than
/// `onEachSide * 2 + 8`, otherwise the first/last two pages and a slider
/// around [current]. `null` stands for a `...` separator.
List<int?> urlWindow(int current, int last, [int onEachSide = 3]) {
  List<int> range(int from, int to) => [for (var p = from; p <= to; p++) p];
  if (last < onEachSide * 2 + 8) {
    return range(1, last);
  }
  final window = onEachSide + 4;
  if (current <= window) {
    return [...range(1, window + onEachSide), null, last - 1, last];
  }
  if (current > last - window) {
    return [1, 2, null, ...range(last - (window + (onEachSide - 1)), last)];
  }
  return [
    1,
    2,
    null,
    ...range(current - onEachSide, current + onEachSide),
    null,
    last - 1,
    last,
  ];
}

/// `simplePaginate()` result: no total, only next/previous.
final class SimplePaginator<T> extends _UrlPaginator
    implements JsonSerializable, Responsable {
  /// A page of [items] without a total, as Laravel's `Paginator`.
  SimplePaginator({
    required this.items,
    required this.perPage,
    required this.currentPage,
    required this.hasMorePages,
    super.path = '/',
    this.pageName = 'page',
    super.query = const <String, String>{},
  });

  /// The models or rows of this page.
  final List<T> items;

  /// The rows per page.
  final int perPage;

  /// The page number, from 1.
  final int currentPage;

  /// Whether a page follows this one.
  final bool hasMorePages;

  /// The query parameter holding the page number (`page`).
  final String pageName;

  /// The position of this page's first row, from 1, or null when empty.
  int? get from => items.isEmpty ? null : (currentPage - 1) * perPage + 1;

  /// The position of this page's last row, or null when empty.
  int? get to =>
      items.isEmpty ? null : (currentPage - 1) * perPage + items.length;

  /// The URL of page [page], keeping the other query parameters.
  String url(int page) =>
      _build(<String, String>{...query, pageName: '${page < 1 ? 1 : page}'});

  /// The URL of the next page, or null on the last.
  String? get nextPageUrl => hasMorePages ? url(currentPage + 1) : null;

  /// The URL of the previous page, or null on the first.
  String? get previousPageUrl => currentPage > 1 ? url(currentPage - 1) : null;

  /// Keeps the current request's query string in page URLs.
  SimplePaginator<T> withQueryString() => appends(Pagination.resolveQuery());

  /// Adds [parameters] to every page URL.
  SimplePaginator<T> appends(Map<String, String> parameters) =>
      SimplePaginator<T>(
        items: items,
        perPage: perPage,
        currentPage: currentPage,
        hasMorePages: hasMorePages,
        path: path,
        pageName: pageName,
        query: <String, String>{...query, ...parameters}..remove(pageName),
      );

  @override
  Map<String, Object?> toJson() => {
    'current_page': currentPage,
    'current_page_url': url(currentPage),
    'data': items,
    'first_page_url': url(1),
    'from': from,
    'next_page_url': nextPageUrl,
    'path': path,
    'per_page': perPage,
    'prev_page_url': previousPageUrl,
    'to': to,
  };

  @override
  Response toResponse(Request request) => Response.json(toJson());
}

/// Opaque cursor for [CursorPaginator], encoded like Laravel's `Cursor`:
/// URL-safe unpadded base64 of the PHP JSON of the boundary row's ordered
/// column values plus `_pointsToNextItems`, so cursors are interchangeable
/// with a Laravel app over the same table.
final class Cursor {
  /// The position after (or before, unless [pointsToNext]) the row whose
  /// ordered columns hold [values].
  const Cursor(this.values, {this.pointsToNext = true});

  /// The ordered columns' values of the row the cursor points past.
  final Map<String, Object?> values;

  /// Whether the cursor reads forward (the next page) or backward.
  final bool pointsToNext;

  /// The cursor in a `?cursor=` value, or null when there is none: the
  /// value is missing, is not base64 of a JSON object, or the object has no
  /// `_pointsToNextItems`, as Laravel's `Cursor::fromEncoded` reads it. The
  /// direction is that entry's truth in PHP (`false`, `0`, `''`, `'0'`,
  /// `null` and an empty list or object point to the previous items).
  ///
  /// The base64 is read more strictly than PHP's `base64_decode` reads it:
  /// a character outside the alphabet (a space, a line feed, `!`), which
  /// PHP skips, makes the value no cursor here.
  static Cursor? decode(String? encoded) {
    if (encoded == null || encoded.isEmpty) {
      return null;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(encoded))),
      );
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, Object?> || !decoded.containsKey(_direction)) {
      return null;
    }
    final direction = decoded.remove(_direction);
    return Cursor(decoded, pointsToNext: _phpTruthy(direction));
  }

  static const String _direction = '_pointsToNextItems';

  /// PHP's truth of a decoded JSON value.
  static bool _phpTruthy(Object? value) => switch (value) {
    null || false || '' || '0' => false,
    final num number => number != 0,
    final List<Object?> list => list.isNotEmpty,
    final Map<Object?, Object?> map => map.isNotEmpty,
    _ => true,
  };

  /// This cursor when a query ordered by [columns] can read it: it holds,
  /// for each of them, a value a column holds (`null`, a string, a bool or
  /// a finite number; a list or a map is none). Otherwise null, which a
  /// paginator reads as no cursor. Other entries are ignored.
  @internal
  Cursor? forColumns(Iterable<String> columns) {
    for (final column in columns) {
      if (!values.containsKey(column)) {
        return null;
      }
      final value = values[column];
      if (value is Iterable<Object?> ||
          value is Map<Object?, Object?> ||
          (value is double && !value.isFinite)) {
        return null;
      }
    }
    return this;
  }

  /// [value], a row's entry under the ordered column [column], as a cursor
  /// holds it: a primitive, as Laravel's `ensureParameterIsPrimitive` makes
  /// a cursor parameter one.
  ///
  /// `null`, a string, a bool, an integer and a finite float are held as
  /// they are. A date is held as text: a [DatabaseDateTime] (PostgreSQL's
  /// date, timestamp and timestamptz columns) as the database's own text
  /// of it, fractional seconds and offset included, and any other
  /// [DateTime] as the framework writes dates (`yyyy-MM-dd HH:mm:ss` in
  /// UTC, [formatDateTime], which has no fraction of a second). A [BigInt]
  /// (an unsigned BIGINT of MySQL above the range of an `int`) is held as
  /// its digits.
  ///
  /// Any other value (bytes of a binary column, a decoded JSON column, an
  /// array, a time of day or an interval object, a float that is not
  /// finite) is a [StateError]: such a column cannot be an ordered column
  /// of `cursorPaginate()`.
  @internal
  static Object? valueOf(String column, Object? value) {
    final held = _held(value);
    if (held == null ||
        held is String ||
        held is bool ||
        held is int ||
        (held is double && held.isFinite)) {
      return held;
    }
    throw StateError(
      'cursorPaginate() cannot order by [$column]: a cursor cannot hold its '
      'value, ${_kind(value)}. An ordered column holds numbers, text, '
      'booleans or dates.',
    );
  }

  /// A date as its text and a [BigInt] as its digits ([valueOf]); any other
  /// value as it is.
  static Object? _held(Object? value) => switch (value) {
    final DatabaseDateTime date => date.text,
    final DateTime date => formatDateTime(date),
    final BigInt number => '$number',
    _ => value,
  };

  /// What [value] is, in the message of a value a cursor cannot hold.
  static String _kind(Object? value) => value is double
      ? 'a number that is not finite'
      : 'a ${value.runtimeType}';

  /// The cursor as a URL-safe base64 string, as Laravel encodes it. A date
  /// and a [BigInt] among the [values] are written as [valueOf] holds them;
  /// a value JSON cannot hold is a [StateError].
  String encode() {
    final String json;
    try {
      json = phpJsonEncode(<String, Object?>{
        for (final MapEntry(:key, :value) in values.entries) key: _held(value),
        _direction: pointsToNext,
      });
    } on JsonUnsupportedObjectError catch (error) {
      throw StateError(
        'A cursor cannot hold ${_kind(error.unsupportedObject)}: its values '
        'are numbers, text, booleans, dates or null.',
      );
    }
    return base64Url.encode(utf8.encode(json)).replaceAll('=', '');
  }
}

/// `cursorPaginate()` result (keyset pagination).
final class CursorPaginator<T> extends _UrlPaginator
    implements JsonSerializable, Responsable {
  /// A page of [items] read from a cursor, as Laravel's `CursorPaginator`.
  CursorPaginator({
    required this.items,
    required this.perPage,
    required this.nextCursor,
    required this.previousCursor,
    super.path = '/',
    this.cursorName = 'cursor',
    super.query = const <String, String>{},
  });

  /// The models or rows of this page.
  final List<T> items;

  /// The rows per page.
  final int perPage;

  /// The cursor of the next page, or null on the last.
  final Cursor? nextCursor;

  /// The cursor of the previous page, or null on the first.
  final Cursor? previousCursor;

  /// The query parameter holding the cursor (`cursor`).
  final String cursorName;

  /// URL of the next page (`null` on the last page).
  String? get nextPageUrl => _url(nextCursor);

  /// URL of the previous page (`null` on the first page).
  String? get previousPageUrl => _url(previousCursor);

  String? _url(Cursor? cursor) => cursor == null
      ? null
      : _build(<String, String>{...query, cursorName: cursor.encode()});

  @override
  Map<String, Object?> toJson() => {
    'data': items,
    'path': path,
    'per_page': perPage,
    'next_cursor': nextCursor?.encode(),
    'next_page_url': nextPageUrl,
    'prev_cursor': previousCursor?.encode(),
    'prev_page_url': previousPageUrl,
  };

  @override
  Response toResponse(Request request) => Response.json(toJson());
}

/// PHP `http_build_query(..., PHP_QUERY_RFC3986)` for flat parameters
/// (Laravel `Arr::query`): `rawurlencode` keys and values joined by `&`.
String rfc3986Query(Map<String, String> parameters) => [
  for (final entry in parameters.entries)
    '${phpRawUrlEncode(entry.key)}=${phpRawUrlEncode(entry.value)}',
].join('&');

/// PHP `json_encode()` with default flags: like [jsonEncode], but `/` is
/// escaped as `\/` and non-ASCII characters as `\uXXXX` (UTF-16 units).
String phpJsonEncode(Object? value) => phpJsonFromDart(jsonEncode(value));
