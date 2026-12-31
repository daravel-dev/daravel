import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

import '../../concurrency/compute_pool.dart';
import '../../concurrency/concurrency.dart';
import '../../foundation/cancellation.dart';
import '../../foundation/container.dart';
import '../../foundation/env.dart';
import '../file_response.dart';
import '../headers.dart';
import '../middleware.dart';
import '../request.dart';
import '../response.dart';
import 'compression_metrics.dart';
import 'vary.dart';

/// Laravel's `cache.headers` middleware (`SetCacheHeaders`):
///
/// ```dart
/// router.get('/catalog', catalog).middleware(const [
///   'cache.headers:public;max_age=3600;etag',
/// ]);
/// ```
///
/// On successful `GET`/`HEAD` responses with a body it sets `Cache-Control`
/// from the options (`public`, `private`, `max_age`, `s_maxage`,
/// `must_revalidate`, `no_cache`, `no_store`, `no_transform`,
/// `proxy_revalidate`, `immutable`, `stale_while_revalidate`,
/// `stale_if_error`), `ETag` (`etag`: a hash of the body) and
/// `Last-Modified` (`last_modified`: a Unix timestamp or a date), and
/// answers `304 Not Modified` when `If-None-Match` (or, without it,
/// `If-Modified-Since`) shows the client's copy is current. Headers are
/// written as in Laravel: directives sorted, `private`
/// added when neither `public`, `private` nor `s-maxage` is given.
final class CacheHeadersMiddleware implements Middleware {
  /// Sets the response headers from [options]: `max_age=60;etag`, as
  /// Laravel's `cache.headers`.
  const CacheHeadersMiddleware(this.options);

  /// `cache.headers:public;max_age=3600;etag` (the alias' parameter).
  factory CacheHeadersMiddleware.fromParams(List<String> params) =>
      CacheHeadersMiddleware(parseOptions(params.join(',')));

  /// Option name → value (`null` for flags such as `public` or `etag`).
  final Map<String, String?> options;

  /// Laravel's `parseOptions`: `public;max_age=3600;etag`.
  static Map<String, String?> parseOptions(String options) {
    final trimmed = options.endsWith(';')
        ? options.substring(0, options.length - 1)
        : options;
    return {
      for (final option in trimmed.split(';'))
        if (option.isNotEmpty)
          option.split('=').first: option.contains('=')
              ? option.substring(option.indexOf('=') + 1)
              : null,
    };
  }

  static const Map<String, String> _directives = {
    'max_age': 'max-age',
    's_maxage': 's-maxage',
    'stale_while_revalidate': 'stale-while-revalidate',
    'stale_if_error': 'stale-if-error',
    'must_revalidate': 'must-revalidate',
    'no_cache': 'no-cache',
    'no_store': 'no-store',
    'no_transform': 'no-transform',
    'proxy_revalidate': 'proxy-revalidate',
    'immutable': 'immutable',
    'public': 'public',
    'private': 'private',
  };

  /// Headers a `304` drops, as in Laravel.
  static const List<String> _notModifiedDrops = [
    'allow',
    'content-encoding',
    'content-language',
    'content-length',
    'content-md5',
    'content-type',
    'last-modified',
  ];

  @override
  Future<Response> handle(Request request, Next next) async {
    final response = await next(request);
    final cacheable = request.method == 'GET' || request.method == 'HEAD';
    final bytes = switch (response.body) {
      BytesBody(:final bytes) => bytes,
      _ => null,
    };
    final hasBody = response.body is StreamBody || (bytes?.isNotEmpty ?? false);
    if (!cacheable ||
        !hasBody ||
        response.status < 200 ||
        response.status >= 300) {
      return response;
    }
    final headers = response.headers.copy();
    if (options.containsKey('etag')) {
      final value = options['etag'];
      final etag =
          value ??
          headers.first('etag') ??
          (bytes == null ? null : '"${md5.convert(bytes)}"');
      if (etag != null) {
        headers.set(
          'etag',
          etag.startsWith('"') || etag.startsWith('W/') ? etag : '"$etag"',
        );
      }
    }
    final lastModified = options['last_modified'];
    if (lastModified != null) {
      final date = _date(lastModified);
      if (date != null) {
        headers.set('last-modified', HttpDate.format(date));
      }
    }
    headers.set('cache-control', _cacheControl(headers));
    if (_notModified(request, headers)) {
      // Before the headers that say it are dropped.
      final withheld = bytes == null || headers.has('content-encoding')
          ? const EmptyBody()
          : EmptyBody.withheld(headers.first('content-type'), bytes.length);
      for (final name in _notModifiedDrops) {
        headers.remove(name);
      }
      return Response(status: 304, headers: headers, body: withheld);
    }
    return Response(
      status: response.status,
      headers: headers,
      body: response.body,
      contentLengthOverride: response.contentLengthOverride,
    );
  }

  String _cacheControl(Headers headers) {
    final directives = <String, String?>{};
    // Every line of the field, which one takes the place of below.
    for (final part in headers.all('cache-control').expand(_divided)) {
      final directive = part.trim();
      if (directive.isNotEmpty) {
        final eq = directive.indexOf('=');
        final name = eq < 0 ? directive : directive.substring(0, eq);
        final value = eq < 0 ? null : directive.substring(eq + 1);
        // These two may name the fields they are of. Two that differ are of
        // the whole answer: no cache may keep more than either allows.
        final isStricter =
            const {'private', 'no-cache'}.contains(name.toLowerCase()) &&
            directives.containsKey(name) &&
            directives[name] != value;
        directives[name] = isStricter ? null : value;
      }
    }
    for (final MapEntry(:key, :value) in options.entries) {
      final directive = _directives[key];
      if (directive == null) {
        continue;
      }
      if (key == 'public') {
        directives.remove('private');
      } else if (key == 'private') {
        directives.remove('public');
      }
      directives[directive] = value;
    }
    if (directives.isEmpty) {
      return headers.has('last-modified') || headers.has('expires')
          ? 'private, must-revalidate'
          : 'no-cache, private';
    }
    final keys = directives.keys.toList()..sort();
    final value = [
      for (final key in keys)
        directives[key] == null ? key : '$key=${directives[key]}',
    ].join(', ');
    return directives.containsKey('public') ||
            directives.containsKey('private') ||
            directives.containsKey('s-maxage')
        ? value
        : '$value, private';
  }

  /// The directives of one [line] of the field. A comma inside a quoted text
  /// (`private="X-A, X-B"`) divides nothing. A quote that is not closed takes
  /// the rest of its line, and is closed here: what is written after it must
  /// not become part of it.
  static List<String> _divided(String line) {
    final parts = <String>[];
    var start = 0;
    var isQuoted = false;
    var isEscaped = false;
    for (var i = 0; i < line.length; i++) {
      final unit = line.codeUnitAt(i);
      if (isEscaped) {
        isEscaped = false;
      } else if (isQuoted && unit == 0x5C) {
        isEscaped = true;
      } else if (unit == 0x22) {
        isQuoted = !isQuoted;
      } else if (unit == 0x2C && !isQuoted) {
        parts.add(line.substring(start, i));
        start = i + 1;
      }
    }
    final last = line.substring(start);
    return parts..add(
      isEscaped
          ? '$last\\"'
          : isQuoted
          ? '$last"'
          : last,
    );
  }

  /// Whether the client's copy is current (RFC 7232: `If-Modified-Since` only
  /// without `If-None-Match`), as Laravel's `isNotModified` asks.
  static bool _notModified(Request request, Headers headers) {
    // Every line of the field, joined (RFC 9110 §5.3).
    final ifNoneMatch = request.headers.all('if-none-match').join(', ');
    final etag = headers.first('etag');
    if (ifNoneMatch.isNotEmpty) {
      if (etag == null) {
        return false;
      }
      return matchesIfNoneMatch(ifNoneMatch, etag);
    }
    final since = request.header('if-modified-since');
    final modified = headers.first('last-modified');
    if (since == null || modified == null) {
      return false;
    }
    try {
      return !HttpDate.parse(since).isBefore(HttpDate.parse(modified));
    } on HttpException {
      return false;
    }
  }

  static DateTime? _date(String value) {
    final seconds = int.tryParse(value);
    if (seconds != null) {
      return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
    }
    try {
      return HttpDate.parse(value);
    } on HttpException {
      return DateTime.tryParse(value)?.toUtc();
    }
  }
}

/// Compresses responses with gzip for clients that accept it
/// (`Accept-Encoding: gzip`): bodies of at least [minLength] bytes with a
/// compressible type (JSON, text, XML, SVG, JavaScript). Streams (server-sent
/// events, downloads) and a `206`, a part of a file, are left alone. A strong `ETag` becomes weak, as the
/// bytes change with the encoding.
///
/// A `304` of `cache.headers` ([CacheHeadersMiddleware]) gets the `ETag` and
/// the `Vary` its `200` would have been sent with. One that a handler makes
/// itself is left as it is: nothing in it tells whether its `200` would
/// have been compressed.
///
/// A body of [offloadAbove] bytes or more (1 MiB) is compressed on a worker
/// isolate (`Concurrency`), so the requests the isolate serves meanwhile do
/// not wait for it (4 to 24 ms per MiB at level 6, more the less the body
/// repeats itself); a smaller one here, where handing it over would cost
/// more than it saves. When the workers stay busy for [offloadWait], or
/// their queue is full (`Concurrency.maxQueue`), the body is sent
/// uncompressed, and counted in `http_responses_uncompressed_total`. When
/// the pool fails otherwise (shut down, a worker lost), it is compressed
/// here.
///
/// Behind a proxy that compresses (Caddy, nginx), leave this out.
final class CompressResponseMiddleware implements Middleware {
  /// Compresses responses of at least [minLength] bytes with gzip at
  /// [level], when the client accepts it.
  const CompressResponseMiddleware({
    this.minLength = 1024,
    this.level = 6,
    this.offloadAbove = 1 << 20,
    this.offloadWait,
  });

  /// The smallest body compressed, in bytes.
  final int minLength;

  /// gzip level, 1 (fastest) to 9 (smallest).
  final int level;

  static const Duration _defaultOffloadWait = Duration(seconds: 2);

  /// `HTTP_COMPRESS_OFFLOAD_WAIT` of [env], 2 s when unset. The application
  /// reads it at boot too, so that a value that is no duration stops the
  /// boot and not the first large response.
  @internal
  static Duration offloadWaitFromEnv(Env env) =>
      env.duration('HTTP_COMPRESS_OFFLOAD_WAIT', _defaultOffloadWait);

  /// Replaces the hand-over to the worker pool in tests (a pool that
  /// fails); null uses `Concurrency.runBytesWithin`.
  @visibleForTesting
  static Future<Uint8List> Function(Uint8List Function() task)? debugOffload;

  /// The smallest body compressed on a worker isolate, in bytes; null
  /// compresses every body on this isolate's event loop.
  final int? offloadAbove;

  /// The longest a body waits for a worker, one that starts included,
  /// before it is sent uncompressed; null, the default, is the
  /// application's `HTTP_COMPRESS_OFFLOAD_WAIT` (2 s). The compression
  /// itself is not timed: a body a worker has taken is waited for.
  ///
  /// [Duration.zero] or less never waits for a busy worker: when all are
  /// busy, the body is sent uncompressed at once. A free worker takes it,
  /// and where there is room for another worker, one is started and waited
  /// for, however long its start takes.
  final Duration? offloadWait;

  @override
  Future<Response> handle(Request request, Next next) async {
    final response = await next(request);
    if (!_acceptsGzip(request.header('accept-encoding'))) {
      return response;
    }
    if (response.status == 304) {
      return _notModified(response);
    }
    final bytes = switch (response.body) {
      BytesBody(:final bytes) => bytes,
      _ => null,
    };
    if (bytes == null ||
        bytes.length < minLength ||
        response.status == 204 ||
        // A part of the bytes that `Content-Range` counts.
        response.status == 206 ||
        response.headers.has('content-encoding') ||
        !compressible(response.headers.first('content-type'))) {
      return response;
    }
    final gzipped = await _gzip(bytes, request);
    // Also when no worker was free: the next answer to the same request may
    // be compressed.
    final varied = response.withHeader(
      'vary',
      varyWith(response.headers, 'Accept-Encoding'),
    );
    if (gzipped == null) {
      return varied;
    }
    final headers = varied.headers.copy()
      ..set('content-encoding', 'gzip')
      ..remove('content-length');
    _weaken(headers);
    return Response(
      status: response.status,
      headers: headers,
      body: BytesBody(gzipped),
      exception: response.exception,
    );
  }

  /// [response], a `304`, with the `ETag` and the `Vary` of the `200` it
  /// stands for (RFC 9110 §15.4.5). A cache holds that `200` under its weak
  /// tag, and must not refresh it from a `304` with a strong one (RFC 9111
  /// §4.3.4). When no worker was free the `200` had the strong tag: the
  /// weak one still names it, as a weak validator.
  Response _notModified(Response response) {
    final body = response.body;
    if (body is! EmptyBody ||
        body.withheldLength < minLength ||
        !compressible(body.withheldType)) {
      return response;
    }
    final varied = response.withHeader(
      'vary',
      varyWith(response.headers, 'Accept-Encoding'),
    );
    _weaken(varied.headers);
    return varied;
  }

  /// Makes a strong `ETag` of [headers] weak.
  static void _weaken(Headers headers) {
    final etag = headers.first('etag');
    if (etag != null && !etag.startsWith('W/')) {
      headers.set('etag', 'W/$etag');
    }
  }

  /// [bytes] compressed, or null when no worker was free to do it.
  Future<List<int>?> _gzip(List<int> bytes, Request request) async {
    final above = offloadAbove;
    if (above == null || bytes.length < above) {
      return GZipCodec(level: level).encode(bytes);
    }
    // Not in the `try`: a setting that cannot be read is no failure of the
    // pool.
    final wait = _wait();
    try {
      final task = _gzipTask(bytes, level);
      return await (debugOffload?.call(task) ??
          Concurrency.runBytesWithin(task, wait));
    } on OperationCancelledException {
      // The request was given up: compressing here would do the work the
      // cancellation stopped, on the event loop every other request waits
      // for.
      rethrow;
    } on ComputePoolSaturatedError catch (error) {
      // The pool dropped the task: it holds the body no longer and never
      // runs it. Not compressed here, however small: bodies that waited
      // together give up together, and one after the other on the event
      // loop, 10 of 1 MiB kept every other request waiting for 310 ms and
      // 50 for 1.4 s (level 6, AOT), against 3 ms when sent as they are. A
      // size limit would not bound that: it is their number that counts.
      //
      // A HEAD on the wire is answered without the body: nothing to count.
      if (request.originalMethod != 'HEAD') {
        Container.currentOrNull?.tryMake<CompressionMetrics>()?.onUncompressed(
          error.queueFull
              ? CompressionMetrics.queueFull
              : CompressionMetrics.wait,
        );
      }
      return null;
    } on Object {
      // The pool was shut down, or lost the worker: the task is pure, so it
      // is done here instead of failing the response.
      return GZipCodec(level: level).encode(bytes);
    }
  }

  Duration _wait() {
    final set = offloadWait;
    if (set != null) {
      return set;
    }
    final env = Container.currentOrNull?.tryMake<Env>();
    return env == null ? _defaultOffloadWait : offloadWaitFromEnv(env);
  }

  /// The task, built here so that it captures [bytes] and [level] only:
  /// a closure of [handle] would carry the request to the worker.
  static Uint8List Function() _gzipTask(List<int> bytes, int level) => () {
    final gzipped = GZipCodec(level: level).encode(bytes);
    return gzipped is Uint8List ? gzipped : Uint8List.fromList(gzipped);
  };

  /// Whether [contentType] is worth compressing.
  static bool compressible(String? contentType) {
    if (contentType == null) {
      return false;
    }
    final type = contentType.split(';').first.trim().toLowerCase();
    return type.startsWith('text/') ||
        type == 'application/json' ||
        type.endsWith('+json') ||
        type == 'application/xml' ||
        type.endsWith('+xml') ||
        type == 'application/javascript' ||
        type == 'image/svg+xml';
  }

  static bool _acceptsGzip(String? header) {
    if (header == null) {
      return false;
    }
    var others = false;
    for (final part in header.split(',')) {
      final pieces = part.split(';');
      final coding = pieces.first.trim().toLowerCase();
      if (coding != 'gzip' && coding != '*') {
        continue;
      }
      final q = pieces
          .skip(1)
          .map((p) => p.trim().toLowerCase())
          .where((p) => p.startsWith('q='))
          .map((p) => double.tryParse(p.substring(2)) ?? 1)
          .firstOrNull;
      final accepted = (q ?? 1) > 0;
      if (coding == 'gzip') {
        return accepted;
      }
      // `*` is every coding the header does not name: gzip may still come.
      others = accepted;
    }
    return others;
  }
}
