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
///
/// A renderer that fails (the error page, or the layout it is in) does not
/// change the answer: the client gets the default one to the first error, a
/// browser as a short HTML page, and the second error is reported too. One
/// that throws an [HttpException] on purpose (`abort(404)`) or a
/// [ValidationException] has chosen another answer, and gets it.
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
    Object failure;
    StackTrace trace;
    try {
      return await _render(error, stackTrace, request);
    } catch (second, secondTrace) {
      failure = second;
      trace = secondTrace;
    }
    var known = identical(failure, error);
    if (!known && _isAnswer(failure)) {
      // Once: a page that fails for its own 404 as well is a page that
      // fails.
      try {
        await _report(failure, trace, request);
        known = true;
        return await _render(failure, trace, request);
      } catch (third, thirdTrace) {
        known = known && identical(third, failure);
        failure = third;
        trace = thirdTrace;
      }
    }
    await _reportRenderer(failure, trace, request, error: error, known: known);
    return _fallback(error, stackTrace, request);
  }

  /// The answer of the first renderer that has one, else the default.
  Future<Response> _render(
    Object error,
    StackTrace stackTrace,
    Request request,
  ) async {
    for (final renderer in _renderers) {
      final response = await renderer.tryRender(error, request);
      if (response != null) {
        return response;
      }
    }
    return _defaultRender(error, stackTrace, request);
  }

  /// Whether a renderer threw [error] as its answer: what `abort` throws, a
  /// 4xx, or a failed validation. The framework's own 5xx is an outage that
  /// the page met (its session, an API behind a breaker).
  static bool _isAnswer(Object error) =>
      error is ValidationException ||
      error is HttpException &&
          (error.status < 500 || error.runtimeType == HttpException);

  /// The default answer to [error] whose own renderer failed. A browser was
  /// to get a page, so it gets one, with nothing of either error in it.
  Response _fallback(Object error, StackTrace stackTrace, Request request) {
    Response answer;
    try {
      answer = _defaultRender(error, stackTrace, request);
    } on Object {
      // The exception's own `render`, which failed before.
      answer = _defaultRender(error, stackTrace, request, selfRender: false);
    }
    if (error is ValidationException ||
        answer.status < 400 ||
        !_wantsPage(request) ||
        !(answer.headers['content-type'] ?? '').contains('json')) {
      return answer;
    }
    final title = '${answer.status} ${reasonPhrases[answer.status] ?? 'Error'}';
    return Response(
      status: answer.status,
      headers: answer.headers,
      body: BytesBody(
        utf8.encode(
          '<!DOCTYPE html>\n<html lang="en"><head><meta charset="utf-8">'
          '<title>$title</title></head><body><h1>$title</h1></body></html>\n',
        ),
      ),
    ).withHeader('content-type', 'text/html; charset=utf-8');
  }

  /// Reports [failure], which a renderer of [error] threw; the reporters
  /// only when they do not know it yet. One that fails in turn is left at
  /// that: the answer goes out.
  Future<void> _reportRenderer(
    Object failure,
    StackTrace trace,
    Request request, {
    required Object error,
    required bool known,
  }) async {
    try {
      if (!_dontReport.any((predicate) => predicate(failure))) {
        // Once a second: a broken page fails for every 404 there is.
        if (_admit((failure.runtimeType, 'renderer')) case final suppressed?) {
          _logger?.error(
            'The renderer of ${error.runtimeType} failed while handling '
            '${request.methodText} ${request.path}; the default answer was '
            'sent',
            error: failure,
            stackTrace: trace,
            context: <String, Object?>{
              'request_id': request.id,
              if (suppressed > 0) 'suppressed': suppressed,
            },
          );
        }
      }
      if (!known) {
        for (final reporter in _reporters) {
          await reporter.tryReport(failure, trace, request);
        }
      }
    } on Object {
      // Said above.
    }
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
      final admitted = _admit(cause.runtimeType);
      if (admitted == null) {
        return;
      }
      suppressed = admitted;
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

  /// When a kind of error that is logged once a second was logged last, and
  /// how many came since.
  final Map<Object, ({int ms, int since})> _logged = {};

  /// Whether the error of [kind] is logged now: how many were not since the
  /// last one, or null when that was less than a second ago.
  int? _admit(Object kind) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _logged[kind];
    if (last != null && (now - last.ms).abs() < 1000) {
      _logged[kind] = (ms: last.ms, since: last.since + 1);
      return null;
    }
    _logged[kind] = (ms: now, since: 0);
    return last?.since ?? 0;
  }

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
    Request request, {
    bool selfRender = true,
  }) {
    if (error is ValidationException) {
      return Response.json(error.toJson(), status: 422);
    }
    final http = error is HttpException ? error : null;
    // Laravel's renderable exceptions: one that renders itself.
    if (selfRender) {
      if (http?.render(request) case final response?) {
        return response;
      }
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
