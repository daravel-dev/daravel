import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart' show internal;

import '../database/query_executor.dart';
import '../foundation/php.dart';
import '../foundation/retry_after.dart';
import '../logging/logger.dart';
import 'debug_error_page.dart';
import 'error_report.dart';
import 'headers.dart';
import 'http_exceptions.dart';
import 'maintenance_answers.dart';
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
/// [PoolExhaustedException] (no database connection became free in time) and
/// the errors named with [unavailable] (the application names the cache's
/// `CacheUnreachableException`): something is busy or gone, and nothing is
/// wrong with the request. They are answered as load shedding answers,
/// `503` with `Retry-After` and `{"message": "Service Unavailable"}`.
///
/// With [debug] (`APP_DEBUG`), everything but an [HttpException] gets the
/// error page (Ignition's). So do those errors, also as the cause of a
/// [ServiceUnavailableHttpException] (a session, a denylist), and stay a
/// `503`: a query awaited outside its transaction fills a small pool without
/// any load, and a developer whose Redis does not run reads why. For a
/// browser ([Request.acceptsHtml], not [Request.expectsJson]) it is an HTML
/// page with the exception, the frames with
/// the source around each line ([sourceLocator]), the request with its
/// sensitive headers masked, the route, the request's queries, the
/// application, the [solution]s, and the whole as Markdown to copy; for
/// any other client the JSON body gains `exception`, `error`, `trace`,
/// `file`, `line`, `frames`, `request`, `queries`, `solutions` and `app`.
/// Without it nothing of that is built, and no source is read.
///
/// An [HttpException] keeps its own response with [debug] too, but for the
/// 404 and 405 of a request no route answers: they name the nearest routes,
/// or the methods and routes of the path, on the page for a browser and as
/// `solutions` in the JSON.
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
  final List<bool Function(Object error)> _unavailable = [
    (error) => error is PoolExhaustedException,
  ];
  final List<bool Function(Object error)> _dontReport =
      <bool Function(Object)>[];
  final List<_SolutionProvider<Object>> _solutions =
      <_SolutionProvider<Object>>[];

  /// What helps with a request no route answered, by its exception.
  final Expando<List<Solution> Function()> _routeMisses = Expando();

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

  /// [error] is the kernel's answer to a request no route answers, and
  /// [solutions] what helps: asked for only when nothing else renders
  /// [error].
  @internal
  void routeMissed(HttpException error, List<Solution> Function() solutions) =>
      _routeMisses[error] = solutions;

  /// Answers exceptions of type [T] that nobody caught with `503` and
  /// `Retry-After` instead of `500`: what the application needs (a search
  /// server, an API) is gone for now. A renderer registered with [render]
  /// comes first. They are logged once a second per type, with the number
  /// of the others (`suppressed`); a reporter hears of each.
  void unavailable<T extends Object>() =>
      _unavailable.add((error) => error is T);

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
    if (error is HttpException &&
        (error.status < 500 || maintenanceAnswers[error] == true)) {
      return;
    }
    // One line a second for a full pool or a cache that is gone, as for load
    // shedding: every request of the spike fails alike, and a log line with a
    // trace for each is work the worker does not have to spare.
    var suppressed = 0;
    if (_unavailableCause(error) case final cause?) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final last = _logged[cause.runtimeType];
      if (last != null && (now - last.ms).abs() < 1000) {
        _logged[cause.runtimeType] = (ms: last.ms, since: last.since + 1);
        return;
      }
      _logged[cause.runtimeType] = (ms: now, since: 0);
      suppressed = last?.since ?? 0;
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

  /// When an error that means [unavailable] was last logged, and how many
  /// came since, by its type.
  final Map<Type, ({int ms, int since})> _logged = {};

  /// The error that means [unavailable]: [error], or what a package's error
  /// or a 503 of the framework (a session, a denylist) is around.
  Object? _unavailableCause(Object error) {
    final cause = switch (error) {
      TransactionFailure(:final cause) => cause,
      ServiceUnavailableHttpException(:final cause?) => cause,
      _ => error,
    };
    return _unavailable.any((means) => means(cause)) ? cause : null;
  }

  static Map<String, String> _busyHeaders() => <String, String>{
    'retry-after': RetryAfterSpread.next(),
    'cache-control': 'no-store',
  };

  Response _defaultRender(
    Object error,
    StackTrace stackTrace,
    Request request,
  ) {
    if (error is ValidationException) {
      return Response.json(error.toJson(), status: 422);
    }
    final http = error is HttpException ? error : null;
    // Laravel's renderable exceptions: one that renders itself.
    if (http?.render(request) case final response?) {
      return response;
    }
    final busy =
        _unavailableCause(error) != null ||
        // The transaction around it failed after a refusal for now: that is
        // still the answer.
        error is! HttpException && request.refusedInTransaction;
    if (error is HttpException && !(busy && debug)) {
      final body = <String, Object?>{'message': error.message};
      final headers = busy
          ? {..._busyHeaders(), ...error.headers}
          : error.headers;
      final missed = debug ? _routeMisses[error] : null;
      if (missed != null) {
        final solutions = _solutionsFor(error, request, missed);
        if (_wantsPage(request)) {
          try {
            // No stack trace: every frame would be the framework's.
            final report = ErrorReport.build(
              error,
              StackTrace.empty,
              request,
              sources: const _NoSources(),
              solutions: solutions,
              queries: DebugQueryLog.current(),
            );
            return debugErrorPageResponse(
              report,
              status: error.status,
              headers: headers,
            );
          } on Object {
            // The page is a help: the JSON below says the same.
          }
        }
        body['solutions'] = [for (final one in solutions) one.toJson()];
      }
      // Laravel answers `AuthenticationException` with a plain
      // response()->json (Handler::unauthenticated); every other HTTP
      // exception goes through prepareJsonResponse.
      return !error.prettyJson
          ? Response.json(body, status: 401, headers: error.headers)
          : laravelErrorResponse(body, status: error.status, headers: headers);
    }
    final status = busy ? 503 : 500;
    final headers = busy
        ? {..._busyHeaders(), ...?http?.headers}
        : const <String, String>{};
    final payload = <String, Object?>{
      'message':
          http?.message ?? (busy ? 'Service Unavailable' : 'Server Error'),
    };
    if (!debug) {
      return laravelErrorResponse(payload, status: status, headers: headers);
    }
    // The page for a browser; for any other client JSON, which gets the
    // frames' places only, so nothing is read or gathered for it.
    final page = _wantsPage(request);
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

  static bool _wantsPage(Request request) =>
      request.acceptsHtml && !request.expectsJson;

  List<Solution> _solutionsFor(
    Object error,
    Request request, [
    List<Solution> Function()? missed,
  ]) {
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
      if (missed != null) ...safely(missed),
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
