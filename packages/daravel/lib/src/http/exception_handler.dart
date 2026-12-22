import 'dart:async';
import 'dart:convert';

import '../database/query_executor.dart';
import '../foundation/php.dart';
import '../foundation/retry_after.dart';
import '../logging/logger.dart';
import 'debug_error_page.dart';
import 'error_report.dart';
import 'headers.dart';
import 'http_exceptions.dart';
import '../validation/validation_exception.dart';
import 'request.dart';
import 'response.dart';

/// Renders an exception of type [T] into a [Response], or returns `null` to
/// fall through to the next renderer. It may be asynchronous: write an audit
/// row, read a translation, encrypt the body.
typedef ExceptionRenderer<T extends Object> = FutureOr<Response?> Function(
  T exception,
  Request request,
);

/// Reports (logs, forwards) an exception of type [T].
typedef ExceptionReporter<T extends Object> = FutureOr<void> Function(
  T exception,
  StackTrace stackTrace,
  Request request,
);

final class _Renderer<T extends Object> {
  const _Renderer(this.render);

  final ExceptionRenderer<T> render;

  FutureOr<Response?> tryRender(Object error, Request request) =>
      error is T ? render(error, request) : null;
}

final class _Reporter<T extends Object> {
  const _Reporter(this.report);

  final ExceptionReporter<T> report;

  FutureOr<void> tryReport(
    Object error,
    StackTrace stackTrace,
    Request request,
  ) => error is T ? report(error, stackTrace, request) : null;
}

final class _SolutionProvider<T extends Object> {
  const _SolutionProvider(this.provide);

  final SolutionProvider<T> provide;

  List<Solution> tryProvide(Object error, Request request) =>
      error is T ? provide(error, request) : const <Solution>[];
}

/// Central exception → response mapping (ADR-009).
///
/// Default rendering produces Laravel-compatible JSON:
/// `{"message": "..."}` for [HttpException]s and
/// `{"message": "Server Error"}` for everything else, but for a
/// [PoolExhaustedException]: no database connection became free in time, so
/// the server is busy and nothing is wrong with the request. It is answered
/// as load shedding answers, `503` with `Retry-After` and
/// `{"message": "Service Unavailable"}`.
///
/// With [debug] (`APP_DEBUG`), everything but an [HttpException] gets the
/// error page (Ignition's), a full pool with its `503` too (a query awaited
/// outside its transaction fills a small one without any load): for a browser ([Request.acceptsHtml], not
/// [Request.expectsJson]) an HTML page with the exception, the frames with
/// the source around each line ([sourceLocator]), the request with its
/// sensitive headers masked, the route, the request's queries, the
/// application, the [solution]s, and the whole as Markdown to copy; for
/// any other client the JSON body gains `exception`, `error`, `trace`,
/// `file`, `line`, `frames`, `request`, `queries`, `solutions` and `app`.
/// Without it nothing of that is built, and no source is read.
final class ExceptionHandler {
  /// Request attribute that makes [handle] rethrow instead of rendering
  /// (`withoutExceptionHandling()` in tests).
  static const String rethrowAttribute = 'daravel.rethrow_exceptions';

  /// A handler reporting to the given logger.
  ExceptionHandler({this._logger});

  Logger? _logger;

  /// Whether error responses include the exception and its trace
  /// (`APP_DEBUG`); never in production.
  bool debug = false;

  final List<_Renderer<Object>> _renderers = <_Renderer<Object>>[];
  final List<_Reporter<Object>> _reporters = <_Reporter<Object>>[];
  final List<bool Function(Object error)> _dontReport =
      <bool Function(Object)>[];
  final List<_SolutionProvider<Object>> _solutions =
      <_SolutionProvider<Object>>[];

  /// Reads the source shown around each frame of the [debug] error page;
  /// a locator that finds nothing (a compiled executable) leaves the
  /// excerpts out.
  SourceLocator sourceLocator = const PackageSourceLocator();

  /// Attaches the logger used for default reporting.
  set logger(Logger logger) => _logger = logger;

  /// Registers a renderer for exceptions of type [T] (first match wins).
  void render<T extends Object>(ExceptionRenderer<T> renderer) =>
      _renderers.add(_Renderer<T>(renderer));

  /// Registers an additional reporter for exceptions of type [T].
  void report<T extends Object>(ExceptionReporter<T> reporter) =>
      _reporters.add(_Reporter<T>(reporter));

  /// Registers fixes for exceptions of type [T], shown on the [debug]
  /// error page after the exception's own ([ProvidesSolution]) and before
  /// the built-in ones (a missing binding, a missing table). A provider
  /// that throws is left out.
  void solution<T extends Object>(SolutionProvider<T> provider) =>
      _solutions.add(_SolutionProvider<T>(provider));

  /// Excludes exceptions of type [T] from default logging.
  void dontReport<T extends Object>() => _dontReport.add((error) => error is T);

  /// Reports then renders [error].
  Future<Response> handle(
    Object error,
    StackTrace stackTrace,
    Request request,
  ) async {
    if (request.attributes[rethrowAttribute] == true) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    await _report(error, stackTrace, request);
    for (final renderer in _renderers) {
      final response = await renderer.tryRender(error, request);
      if (response != null) {
        return response;
      }
    }
    return _defaultRender(error, stackTrace, request);
  }

  Future<void> _report(
    Object error,
    StackTrace stackTrace,
    Request request,
  ) async {
    for (final reporter in _reporters) {
      await reporter.tryReport(error, stackTrace, request);
    }
    if (_dontReport.any((predicate) => predicate(error))) {
      return;
    }
    if (error is ClientDisconnectedException) {
      // Worth a line, not an alert: the client went away mid-body.
      _logger?.info(
        'Client disconnected before the body of ${request.methodText} '
        '${request.path} had arrived',
        <String, Object?>{
          'request_id': request.id,
          // `dart:io` ends its text with the URI, query string included:
          // the path is in the message already.
          if (error.cause case final cause?)
            'cause': '$cause'
                .split('\n')
                .first
                .replaceFirst(RegExp(r', uri = .*$'), ''),
        },
      );
      return;
    }
    if (error is HttpException && error.status < 500) {
      return;
    }
    // One line a second for a full pool, as for load shedding: every request
    // of the spike fails alike, and a log line with a trace for each is work
    // the worker does not have to spare.
    var suppressed = 0;
    if (_poolExhausted(error)) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if ((now - _lastPoolLogMs).abs() < 1000) {
        _poolSuppressed++;
        return;
      }
      _lastPoolLogMs = now;
      suppressed = _poolSuppressed;
      _poolSuppressed = 0;
    }
    _logger?.error(
      'Unhandled exception while handling ${request.methodText} '
      '${request.path}',
      error: error,
      stackTrace: stackTrace,
      context: <String, Object?>{
        'request_id': request.id,
        if (suppressed > 0) 'suppressed': suppressed,
      },
    );
  }

  /// When a full pool was last logged, and how many came since.
  int _lastPoolLogMs = 0;
  int _poolSuppressed = 0;

  /// Whether [error] is a [PoolExhaustedException], or a package's error
  /// around one.
  static bool _poolExhausted(Object error) =>
      (error is TransactionFailure ? error.cause : error)
          is PoolExhaustedException;

  Response _defaultRender(
    Object error,
    StackTrace stackTrace,
    Request request,
  ) {
    if (error is ValidationException) {
      return Response.json(error.toJson(), status: 422);
    }
    if (error is HttpException) {
      // Laravel's renderable exceptions: one that renders itself.
      if (error.render(request) case final response?) {
        return response;
      }
      final body = <String, Object?>{'message': error.message};
      // Laravel answers `AuthenticationException` with a plain
      // response()->json (Handler::unauthenticated); every other HTTP
      // exception goes through prepareJsonResponse.
      return !error.prettyJson
          ? Response.json(body, status: 401, headers: error.headers)
          : laravelErrorResponse(
              body,
              status: error.status,
              headers: error.headers,
            );
    }
    final busy = _poolExhausted(error);
    final status = busy ? 503 : 500;
    final headers = busy
        ? <String, String>{
            'retry-after': RetryAfterSpread.next(),
            'cache-control': 'no-store',
          }
        : const <String, String>{};
    final payload = <String, Object?>{
      'message': busy ? 'Service Unavailable' : 'Server Error',
    };
    if (!debug) {
      return laravelErrorResponse(payload, status: status, headers: headers);
    }
    // The page for a browser; for any other client JSON, which gets the
    // frames' places only, so nothing is read or gathered for it.
    final page = request.acceptsHtml && !request.expectsJson;
    ErrorReport? report;
    try {
      report = ErrorReport.build(
        error,
        stackTrace,
        request,
        sources: page ? sourceLocator : const _NoSources(),
        solutions: page ? _solutionsFor(error, request) : const <Solution>[],
        queries: page ? DebugQueryLog.current() : null,
      );
    } on Object {
      // The page is a help: a failure building it leaves the trace below.
      report = null;
    }
    if (report != null && page) {
      return debugErrorPageResponse(report, status: status, headers: headers);
    }
    payload['exception'] = error.runtimeType.toString();
    payload['error'] = error.toString();
    payload['trace'] = stackTrace.toString().trimRight().split('\n');
    if (report != null) {
      payload.addAll(report.toJson());
    }
    return laravelErrorResponse(payload, status: status, headers: headers);
  }

  List<Solution> _solutionsFor(Object error, Request request) {
    List<Solution> safely(List<Solution> Function() provide) {
      try {
        return provide();
      } on Object {
        return const <Solution>[];
      }
    }

    return <Solution>[
      if (error is ProvidesSolution) ...safely(() => error.solutions),
      for (final provider in _solutions)
        ...safely(() => provider.tryProvide(error, request)),
      ...safely(() => ErrorReport.builtIn(error)),
    ];
  }
}

/// Laravel's `Handler::prepareJsonResponse` body: the error as JSON with
/// `JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES` (four-space indent, `/`
/// kept, non-ASCII as `` escapes), as Laravel 8 to 13 send every error
/// but 401 `Unauthenticated.` and 422 validation errors.
Response laravelErrorResponse(
  Map<String, Object?> body, {
  required int status,
  Map<String, String> headers = const <String, String>{},
}) {
  final pretty = const JsonEncoder.withIndent('    ')
      .convert(jsonDecode(Response.encodeJson(body)));
  final encoded = phpJsonFromDart(pretty, escapeSlashes: false);
  return Response(
    status: status,
    headers: Headers(<String, Object>{
      ...headers,
      'content-type': 'application/json',
    }),
    body: BytesBody(utf8.encode(encoded)),
  );
}

/// The sources of no file: the JSON body shows none.
final class _NoSources implements SourceLocator {
  const _NoSources();

  @override
  List<String>? lines(Uri uri) => null;
}
