import 'dart:convert';

import 'package:meta/meta.dart';

import '../../foundation/clock.dart';
import '../../foundation/slashes.dart';
import '../../foundation/config.dart';
import '../../foundation/container.dart';
import '../../foundation/locale.dart';
import '../../foundation/php.dart';
import '../../foundation/untrusted_json.dart';
import '../../http/json_utf8_writer.dart';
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

  /// Query parameters of the current request (for `withQueryString()`). The
  /// values of a list, `a[]=1&a[]=2`, are under `a[0]` and `a[1]`, as Laravel
  /// writes them.
  static Map<String, String> resolveQuery() {
    final request = _request();
    if (request == null) {
      return const <String, String>{};
    }
    final query = request.query;
    if (!query.keys.any((name) => name.contains('[]'))) {
      return query;
    }
    final flat = <String, String>{};
    void add(String name, Object? value) {
      switch (value) {
        case final Map<Object?, Object?> map:
          map.forEach((key, value) => add('$name[$key]', value));
        case final List<Object?> list:
          for (var i = 0; i < list.length; i++) {
            add('$name[$i]', list[i]);
          }
        default:
          flat[name] = '${value ?? ''}';
      }
    }

    request.queryInput.forEach(add);
    return flat;
  }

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

  /// [_build] for [query] with a page number as [name], in two: what stands
  /// before and behind the digits, which alone tell it from the next one.
  (String, String) _aroundPage(String name) {
    final parameters = {...query, name: ''};
    final before = StringBuffer(path)..write(path.contains('?') ? '&' : '?');
    final after = StringBuffer();
    var out = before;
    var first = true;
    for (final MapEntry(:key, :value) in parameters.entries) {
      out
        ..write(first ? '' : '&')
        ..write(phpRawUrlEncode(key))
        ..write('=')
        ..write(phpRawUrlEncode(value));
      first = false;
      if (key == name) {
        out = after;
      }
    }
    return (before.toString(), after.toString());
  }

  /// The URL of each page, on what is built once.
  String Function(int page) _pageUrls(String name) {
    final (start, end) = _aroundPage(name);
    // The first, the last and the next page are among the links again.
    final made = <int, String>{};
    return (page) => made[page] ??= '$start${page < 1 ? 1 : page}$end';
  }

  /// [_pageUrls] for an answer.
  JsonNumbered _pageUrlsAsJson(String name) {
    if (query.isNotEmpty) {
      final (start, end) = _aroundPage(name);
      return JsonNumbered(start, end);
    }
    if (_last case (path: final path, name: final last, :final urls)
        when path == this.path && last == name) {
      return urls;
    }
    final (start, end) = _aroundPage(name);
    final urls = JsonNumbered(start, end);
    _last = (path: path, name: name, urls: urls);
    return urls;
  }

  /// Those of the page answered last without other parameters: the next one
  /// is often of the same route.
  static ({String path, String name, JsonNumbered urls})? _last;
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
  List<Map<String, Object?>> get links => _links(_pageUrls(pageName));

  List<Map<String, Object?>> _links(String Function(int page) url) => _linksAs(
    url,
    (url, label, active) => {'url': url, 'label': label, 'active': active},
    (url, label, page, active) => {
      'url': url,
      'label': label,
      'page': page,
      'active': active,
    },
  );

  /// The links, each made by [link], or by [paged] when it has the `page` key.
  List<L> _linksAs<L, U>(
    U Function(int page) url,
    L Function(U? url, String label, bool active) link,
    L Function(U? url, String label, int? page, bool active) paged,
  ) {
    final withPage = currentLaravelCompat() >= 12;
    L made(U? url, String label, int? page, bool active) =>
        withPage ? paged(url, label, page, active) : link(url, label, active);
    return <L>[
      made(
        currentPage > 1 ? url(currentPage - 1) : null,
        translationLine('pagination.previous') ?? '&laquo; Previous',
        currentPage > 1 ? currentPage - 1 : null,
        false,
      ),
      for (final page in urlWindow(currentPage, lastPage, onEachSide))
        if (page == null)
          link(null, '...', false)
        else
          made(url(page), '$page', page, page == currentPage),
      made(
        hasMorePages ? url(currentPage + 1) : null,
        translationLine('pagination.next') ?? 'Next &raquo;',
        hasMorePages ? currentPage + 1 : null,
        false,
      ),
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
  Map<String, Object?> toJson() {
    final url = _pageUrls(pageName);
    return {
      'current_page': currentPage,
      'data': items,
      'first_page_url': url(1),
      'from': from,
      'last_page': lastPage,
      'last_page_url': url(lastPage),
      'links': _links(url),
      'next_page_url': hasMorePages ? url(currentPage + 1) : null,
      'path': path,
      'per_page': perPage,
      'prev_page_url': currentPage > 1 ? url(currentPage - 1) : null,
      'to': to,
      'total': total,
    };
  }

  /// The answer has the bytes of [toJson], whose maps are not made for it.
  @override
  Response toResponse(Request request) {
    final urls = _pageUrlsAsJson(pageName);
    JsonNumber url(int page) => urls[page < 1 ? 1 : page];
    return Response.json(
      JsonMembers(_names, [
        currentPage,
        items,
        url(1),
        from,
        lastPage,
        url(lastPage),
        _linksAs(
          url,
          (url, label, active) => JsonMembers(_linkNames, [url, label, active]),
          (url, label, page, active) =>
              JsonMembers(_pagedLinkNames, [url, label, page, active]),
        ),
        hasMorePages ? url(currentPage + 1) : null,
        path,
        perPage,
        currentPage > 1 ? url(currentPage - 1) : null,
        to,
        total,
      ]),
    );
  }

  // The names in [toJson], in its order, as they are written.
  static final List<JsonKey> _names = _keys(const [
    'current_page',
    'data',
    'first_page_url',
    'from',
    'last_page',
    'last_page_url',
    'links',
    'next_page_url',
    'path',
    'per_page',
    'prev_page_url',
    'to',
    'total',
  ]);
  static final List<JsonKey> _linkNames = _keys(const [
    'url',
    'label',
    'active',
  ]);
  static final List<JsonKey> _pagedLinkNames = _keys(const [
    'url',
    'label',
    'page',
    'active',
  ]);

  static List<JsonKey> _keys(List<String> names) =>
      List.generate(names.length, (i) => JsonKey(names[i]), growable: false);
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

  /// The page as Laravel's `Paginator::toArray()` writes it for the
  /// `COMPAT_LARAVEL_VERSION` of the application: `current_page_url` from
  /// Laravel 12 (added in 12.15.0), not before.
  @override
  Map<String, Object?> toJson() => {
    'current_page': currentPage,
    if (currentLaravelCompat() >= 12) 'current_page_url': url(currentPage),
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
  const Cursor(this.values, {this.pointsToNext = true}) : _decoded = false;

  /// A cursor read from text ([decode]).
  const Cursor._decoded(this.values, this.pointsToNext) : _decoded = true;

  /// The ordered columns' values of the row the cursor points past.
  ///
  /// A cursor that `cursorPaginate()` makes holds each value as the row
  /// holds it, except a date and a [BigInt], which it holds as text
  /// ([held]). Passed on in code (`cursorPaginate(cursor: page.nextCursor)`)
  /// the values are bound as they are; [encode] writes numbers, text,
  /// booleans and null only.
  final Map<String, Object?> values;

  /// Whether the cursor reads forward (the next page) or backward.
  final bool pointsToNext;

  /// Whether the values were read from text, where a list, a map or a
  /// number that is not finite is not the value of a column ([forColumns]).
  final bool _decoded;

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
      decoded = decodeUntrustedJson(
        base64Url.decode(base64Url.normalize(encoded)),
      );
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, Object?> || !decoded.containsKey(_direction)) {
      return null;
    }
    final direction = decoded.remove(_direction);
    return Cursor._decoded(decoded, _phpTruthy(direction));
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

  /// This cursor when a query ordered by [columns] can read it: it has an
  /// entry for each of them. Otherwise null, which a paginator reads as no
  /// cursor. Other entries are ignored.
  ///
  /// A cursor read from text ([decode]) must also hold, for each of them, a
  /// value a column holds: `null`, a string, a bool or a finite number. A
  /// list, a map or a number that is not finite makes it no cursor. The
  /// values of a cursor built in code are taken as they are.
  @internal
  Cursor? forColumns(Iterable<String> columns) {
    for (final column in columns) {
      if (!values.containsKey(column)) {
        return null;
      }
      if (_decoded && !_written(values[column])) {
        return null;
      }
    }
    return this;
  }

  /// Whether [value] is one [encode] writes and [decode] reads back as the
  /// value of a column: `null`, a string, a bool, an integer or a finite
  /// float.
  static bool _written(Object? value) =>
      value == null ||
      value is String ||
      value is bool ||
      value is int ||
      (value is double && value.isFinite);

  /// [value], a row's entry under an ordered column, as a cursor that
  /// `cursorPaginate()` makes holds it. Laravel's
  /// `ensureParameterIsPrimitive` makes a cursor parameter a primitive the
  /// same way.
  ///
  /// A date is held as text: a [DatabaseDateTime] (PostgreSQL's date,
  /// timestamp and timestamptz columns) as the database's own text of it,
  /// fractional seconds and offset included, and any other [DateTime] as
  /// the framework writes dates (`yyyy-MM-dd HH:mm:ss` in UTC,
  /// [formatDateTime]) followed, when it has a fraction of a second, by
  /// `.` and its microseconds without trailing zeros. A [BigInt] (an
  /// unsigned BIGINT of MySQL above the range of an `int`) is held as its
  /// digits. Any other value is held as it is.
  @internal
  static Object? held(Object? value) => switch (value) {
    final DatabaseDateTime date => date.text,
    final DateTime date => '${formatDateTime(date)}${_fraction(date)}',
    final BigInt number => '$number',
    _ => value,
  };

  /// The fraction of a second of [date] as PostgreSQL writes one: nothing
  /// when it is zero, else `.` and the microseconds without trailing zeros.
  static String _fraction(DateTime date) {
    final micros = date.millisecond * 1000 + date.microsecond;
    if (micros == 0) {
      return '';
    }
    final digits = micros.toString().padLeft(6, '0');
    return '.${digits.replaceFirst(RegExp(r'0+$'), '')}';
  }

  /// The cursor as a URL-safe base64 string, as Laravel encodes it.
  ///
  /// It writes numbers, text, booleans and null, and a date and a [BigInt]
  /// as [held] holds them. An entry of any other value (bytes, a list, a
  /// map, an object of a driver, a number that is not finite) is a
  /// [StateError] that names the entry: [decode] would not read it back as
  /// the value of a column.
  String encode() {
    final written = <String, Object?>{};
    for (final MapEntry(:key, :value) in values.entries) {
      final entry = held(value);
      if (!_written(entry)) {
        throw StateError(
          'A cursor cannot be written with the value of [$key], '
          '${value is double ? 'a number that is not finite' : 'a ${value.runtimeType}'}: '
          'it writes numbers, text, booleans, dates and null. Order by a '
          'column that holds those to hand the cursor to a client.',
        );
      }
      written[key] = entry;
    }
    written[_direction] = pointsToNext;
    return base64Url
        .encode(utf8.encode(phpJsonEncode(written)))
        .replaceAll('=', '');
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

  /// The page as Laravel's `CursorPaginator` writes it for the
  /// `COMPAT_LARAVEL_VERSION` of the application, each cursor encoded
  /// ([Cursor.encode]): `next_cursor` and `prev_cursor` from Laravel 9
  /// (added in 9.1.0), not in Laravel 8. A cursor whose value cannot be
  /// written (the first or the last row of the page holds bytes, a list, a
  /// map, an object of a driver or a number that is not finite in an
  /// ordered column) is a [StateError] here, and so in [nextPageUrl],
  /// [previousPageUrl] and [toResponse]; [nextCursor] and [previousCursor]
  /// hold it for a walk in code.
  @override
  Map<String, Object?> toJson() {
    final withCursors = currentLaravelCompat() >= 9;
    return {
      'data': items,
      'path': path,
      'per_page': perPage,
      if (withCursors) 'next_cursor': nextCursor?.encode(),
      'next_page_url': nextPageUrl,
      if (withCursors) 'prev_cursor': previousCursor?.encode(),
      'prev_page_url': previousPageUrl,
    };
  }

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
