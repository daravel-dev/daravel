import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart' show internal;

import '../database/database_manager.dart';
import '../database/query_executor.dart';
import '../database/saved_apart.dart';
import '../foundation/container.dart';
import '../foundation/php.dart';
import '../foundation/retry_after.dart';
import '../logging/logger.dart';
import 'debug_error_page.dart';
import 'error_report.dart';
import 'expected_answer.dart';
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
  _Reporter(this.report);

  final ExceptionReporter<T> report;

  /// Whether an answer went out without it, and it has ended nothing since.
  bool isLate = false;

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
/// [PoolExhaustedException] (no database connection became free in time), a
/// [DatabaseUnreachableException] (the database server is gone) and the errors
/// named with [unavailable] (the application names the cache's
/// `CacheUnreachableException`): something is busy or gone, and nothing is
/// wrong with the request. They are answered as load shedding answers,
/// `503` with `Retry-After` and `{"message": "Service Unavailable"}`.
///
/// A write that may have happened ([UnknownWriteException], and
/// [UnknownCommitException] for the `COMMIT` of a transaction) is none of them,
/// whatever error is around it: it is a `500` that does not ask the client for
/// another try, for that would write twice. So is an outage that came when
/// something was saved for certain: in work after the commit of a transaction
/// (`DB.afterCommit`), or in saving a database session after a request that
/// may write.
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
///
/// The log is not written once for each request of a flood, which fills the
/// disk of a small server within hours. An error answered `503`, or of a write
/// that may have happened, is one line a second. Any other is a line each up to
/// five times a second (the same type and text from the same place), and beyond
/// that one line a second as well. The line after some that were left out says
/// how many (`suppressed`), and carries the stack trace once a minute. A
/// reporter hears of each.
///
/// A reporter never decides on the answer: one that throws is logged and the
/// next one is told, and the answer waits for them for [reportTimeout] at
/// most.
final class ExceptionHandler {
  /// Request attribute that makes [handle] rethrow instead of rendering
  /// (`withoutExceptionHandling()` in tests).
  static const String rethrowAttribute = 'daravel.rethrow_exceptions';

  /// Request attribute that says, when true, that the route has run and may
  /// have written: an outage met since then, or a `503` thrown since then, is
  /// a `500` that does not ask the client to send the request again.
  static const String hasRunAttribute = 'daravel.has_run';

  /// A handler reporting to the given logger.
  ExceptionHandler({this._logger});

  Logger? _logger;

  /// Whether error responses include the exception and its trace
  /// (`APP_DEBUG`); never in production.
  bool debug = false;

  final List<_Renderer<Object>> _renderers = <_Renderer<Object>>[];
  final List<_Reporter<Object>> _reporters = <_Reporter<Object>>[];
  final List<bool Function(Object error)> _unavailable = [
    (error) =>
        error is PoolExhaustedException ||
        error is DatabaseUnreachableException,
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

  /// How long an answer waits for the reporters of its error, all together,
  /// with those of the errors that its renderers throw.
  /// One that takes longer goes on by itself, and until one of its reports
  /// has ended no other answer waits for it: a monitoring service that hangs
  /// costs a request this time once, and not each one.
  Duration reportTimeout = const Duration(seconds: 3);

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
  /// of the others (`suppressed`) and, while they keep coming, the stack trace
  /// once a minute; a reporter hears of each.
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
    // One for the answer: a renderer that fails is reported as well.
    final waited = Stopwatch();
    await _report(error, stackTrace, request, waited);
    Object failure;
    StackTrace trace;
    // Whether the exception's own `render` has had its turn: not again then.
    var rendered = false;
    try {
      final answer = await _registered(error, request);
      if (answer != null) {
        return answer;
      }
      rendered = true;
      return _defaultRender(error, stackTrace, request);
    } catch (second, secondTrace) {
      failure = second;
      trace = secondTrace;
    }
    var known = identical(failure, error);
    if (!known && _isAnswer(failure)) {
      // Once: a page that fails for its own 404 as well is a page that
      // fails.
      try {
        await _report(failure, trace, request, waited);
        known = true;
        return await _render(failure, trace, request);
      } catch (third, thirdTrace) {
        known = known && identical(third, failure);
        failure = third;
        trace = thirdTrace;
      }
    }
    await _reportRenderer(
      failure,
      trace,
      request,
      waited,
      error: error,
      known: known,
    );
    return _fallback(error, stackTrace, request, selfRender: !rendered);
  }

  /// The answer of the first renderer that has one, else the default.
  Future<Response> _render(
    Object error,
    StackTrace stackTrace,
    Request request,
  ) async =>
      await _registered(error, request) ??
      _defaultRender(error, stackTrace, request);

  /// The answer of the first registered renderer that has one.
  Future<Response?> _registered(Object error, Request request) async {
    for (final renderer in _renderers) {
      final response = await renderer.tryRender(error, request);
      if (response != null) {
        return response;
      }
    }
    return null;
  }

  /// Whether a renderer threw [error] as its answer: what `abort` throws, a
  /// 4xx, or a failed validation. The framework's own 5xx is an outage that
  /// the page met (its session, an API behind a breaker).
  static bool _isAnswer(Object error) =>
      error is ValidationException ||
      error is HttpException &&
          (error.status < 500 || error.runtimeType == HttpException);

  /// The default answer to [error] whose renderer failed; with [selfRender]
  /// the exception's own `render` was not asked yet. A browser was
  /// to get a page, so it gets one, with nothing of either error in it.
  Response _fallback(
    Object error,
    StackTrace stackTrace,
    Request request, {
    required bool selfRender,
  }) {
    Response answer;
    try {
      answer = _defaultRender(
        error,
        stackTrace,
        request,
        selfRender: selfRender,
      );
    } on Object {
      // The exception's own `render`.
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
    Request request,
    Stopwatch waited, {
    required Object error,
    required bool known,
  }) async {
    try {
      if (!_dontReport.any((predicate) => predicate(failure))) {
        // Once a second: a broken page fails for every 404 there is.
        if (_admit((failure.runtimeType, 'renderer')) case final line?) {
          _logger?.error(
            'The renderer of ${error.runtimeType} failed while handling '
            '${request.methodText} ${request.path}; the default answer was '
            'sent',
            error: failure,
            stackTrace: line.traced ? trace : null,
            context: <String, Object?>{
              'request_id': request.id,
              if (line.suppressed > 0) 'suppressed': line.suppressed,
            },
          );
        }
      }
      if (!known) {
        await _tell(failure, trace, request, waited);
      }
    } on Object {
      // Said above.
    }
  }

  /// Tells every reporter of [error]. [waited] runs while the answer waits
  /// for them, up to [reportTimeout].
  Future<void> _tell(
    Object error,
    StackTrace stackTrace,
    Request request,
    Stopwatch waited,
  ) async {
    waited.start();
    for (final reporter in _reporters) {
      final FutureOr<void> told;
      try {
        told = reporter.tryReport(error, stackTrace, request);
      } catch (failure, trace) {
        _reporterFailed(failure, trace, request);
        continue;
      }
      if (told is! Future<void>) {
        continue;
      }
      final ended = told
          .then<void>(
            (_) {},
            onError: (Object failure, StackTrace trace) =>
                _reporterFailed(failure, trace, request),
          )
          .whenComplete(() => reporter.isLate = false);
      if (reporter.isLate) {
        continue;
      }
      await ended.timeout(
        reportTimeout - waited.elapsed,
        onTimeout: () {
          reporter.isLate = true;
          _reporterFailed(
            TimeoutException('The report has not ended', reportTimeout),
            null,
            request,
          );
        },
      );
    }
    waited.stop();
  }

  /// Logs what became of a reporter, once a second: it fails for every error
  /// there is.
  void _reporterFailed(Object failure, StackTrace? trace, Request request) {
    if (_admit((failure.runtimeType, 'reporter')) case final line?) {
      _logger?.error(
        'An exception reporter failed while handling ${request.methodText} '
        '${request.path}; the answer does not depend on it',
        error: failure,
        stackTrace: line.traced ? trace : null,
        context: <String, Object?>{
          'request_id': request.id,
          if (line.suppressed > 0) 'suppressed': line.suppressed,
        },
      );
    }
  }

  Future<void> _report(
    Object error,
    StackTrace stackTrace,
    Request request,
    Stopwatch waited,
  ) async {
    if (_reporters.isNotEmpty) {
      await _tell(error, stackTrace, request, waited);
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
        (error.status < 500 ||
            error is ExpectedAnswer ||
            maintenanceAnswers[error] == true)) {
      return;
    }
    // Every request of a spike or an outage fails alike, and a log line with a
    // trace for each is work the worker does not have to spare, and hundreds
    // of megabytes in minutes.
    final cause = _lostWrite(error) ?? _unavailableCause(error);
    final line = cause == null
        ? _admit(_placeOf(error, stackTrace), atOnce: _atOnce)
        : _admit((
            cause.runtimeType,
            // Two databases that are gone are two lines.
            cause is QueryException ? cause.connectionName : null,
          ));
    if (line == null) {
      return;
    }
    _logger?.errorWithNotes(
      'Unhandled exception while handling ${request.methodText} '
      '${request.path}',
      error: error,
      stackTrace: line.traced ? stackTrace : null,
      context: <String, Object?>{
        'request_id': request.id,
        if (line.suppressed > 0) 'suppressed': line.suppressed,
      },
      notes: debug
          ? () => ErrorReport.terminalNotes(error, stackTrace, sourceLocator)
          : null,
    );
  }

  /// How often a second an error that is no outage is logged before the rest
  /// is only counted.
  static const int _atOnce = 5;

  /// How many kinds of errors are remembered: their texts can hold what a
  /// request sent.
  static const int _kinds = 256;

  /// The errors logged of late, the longest silent first.
  final Map<Object, _Repeats> _logged = {};

  /// Whether the error of [kind] is logged now, and how: null when it is only
  /// counted. A kind is logged [atOnce] times a second, and once a second
  /// while more of it come than that.
  ({int suppressed, bool traced})? _admit(Object kind, {int atOnce = 1}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final known = _logged.remove(kind);
    final repeats = _logged[kind] = known ?? _Repeats();
    if (_logged.length > _kinds) {
      _logged.remove(_logged.keys.first);
    }
    final passed = (now - repeats.second).abs();
    if (known != null && passed < 1000) {
      if (repeats.left == 0) {
        repeats.suppressed++;
        return null;
      }
      repeats
        ..left -= 1
        ..tracedAt = now;
      return (suppressed: 0, traced: true);
    }
    final suppressed = repeats.suppressed;
    final isFlood = suppressed > 0 && passed < 10000;
    final traced = !isFlood || (now - repeats.tracedAt).abs() >= 60000;
    repeats
      ..second = now
      ..left = isFlood ? 0 : atOnce - 1
      ..suppressed = 0;
    if (traced) {
      repeats.tracedAt = now;
    }
    return (suppressed: suppressed, traced: traced);
  }

  static final RegExp _numbers = RegExp(
    r'(\b(?:status|code)[ :=]+)?\d+',
    caseSensitive: false,
  );

  /// What makes two errors the same for the log: type, text and place. Numbers
  /// do not count, for a port or an id differs each time, but for a status or
  /// a code: a 401 is not one more 500.
  static Object _placeOf(Object error, StackTrace stackTrace) {
    String text;
    try {
      text = '$error'.split('\n').first;
    } on Object {
      // One that cannot say what it is.
      text = '';
    }
    if (text.length > 300) {
      text = text.substring(0, 300);
    }
    return (
      error.runtimeType,
      text.replaceAllMapped(_numbers, (m) => m[1] == null ? '0' : m[0]!),
      '$stackTrace'.split('\n').take(3).join('\n'),
    );
  }

  /// Whether [error] is one of [unavailable], or is around one.
  @internal
  bool isUnavailable(Object error) => _unavailableCause(error) != null;

  /// The error that means [unavailable]: [error], or what a package's error
  /// or a 503 of the framework (a session, a denylist) is around.
  Object? _unavailableCause(Object error) {
    for (final one in causesOf(error)) {
      if (_unavailable.any((means) => means(one))) {
        return one;
      }
      if (one is QueryException) {
        return null; // What the driver said is no outage by itself.
      }
    }
    return null;
  }

  /// The write that may have happened and that [error] is, or is around.
  static Object? _lostWrite(Object error) =>
      DatabaseManager.isUnknownCommit(error)
      ? causesOf(error).firstWhere(
          (one) => one is QueryException || one is UnknownCommitException,
        )
      : null;

  /// Whether [error] must not ask the client for another try, although it is of
  /// something that is gone for now: something may be saved, or is.
  bool _isTooLateToRepeat(Object error, Request request) {
    if (DatabaseManager.isUnknownCommit(error)) {
      return true;
    }
    final isUnavailable = _unavailableCause(error) != null;
    if (!isUnavailable &&
        !(error is HttpException &&
            error.status == 503 &&
            maintenanceAnswers[error] != true)) {
      return false;
    }
    // The application may have caught the error that said so, or show it as one
    // of its own.
    final apart = SavedApart.of(Scope.current);
    // Also a bare 503: a store of the application's own fails with an error
    // that nobody has registered as an outage.
    return request.attributes[hasRunAttribute] == true ||
        DatabaseManager.isAfterCommit(error) ||
        (apart?.isUnknown ?? false) ||
        (apart?.isLate ?? false);
  }

  /// The status and the headers [handle] gives [error] by itself, for a
  /// renderer that only writes the body (an error page of the application).
  ///
  /// It is the one place that knows when a `503` may ask the client to send
  /// the request again: not when something is saved, or may be, before the
  /// outage came.
  ({int status, Map<String, String> headers}) statusOf(
    Object error,
    Request request,
  ) {
    if (error is ValidationException) {
      return (status: 422, headers: const <String, String>{});
    }
    final tooLate = _isTooLateToRepeat(error, request);
    final http = error is HttpException && !tooLate ? error : null;
    final busy = !tooLate && _isForNow(error, request);
    return (
      status: http?.status ?? (busy ? 503 : 500),
      headers: {if (busy) ..._busyHeaders(), ...?http?.headers},
    );
  }

  bool _isForNow(Object error, Request request) =>
      _unavailableCause(error) != null ||
      // The transaction around it failed after a refusal for now: that is
      // still the answer.
      (request.lostWithRefusal?.call(error) ?? false);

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
    // A session or a denylist that could not be written says 503 around it.
    final tooLate = _isTooLateToRepeat(error, request);
    final http = error is HttpException && !tooLate ? error : null;
    // Laravel's renderable exceptions: one that renders itself.
    if (selfRender) {
      if (http?.render(request) case final response?) {
        return response;
      }
    }
    final busy = !tooLate && _isForNow(error, request);
    final (:status, :headers) = statusOf(error, request);
    if (error is HttpException && !tooLate && !(busy && debug)) {
      final body = <String, Object?>{'message': error.message};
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
              status: status,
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
          : laravelErrorResponse(body, status: status, headers: headers);
    }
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

/// How often an error came lately ([ExceptionHandler._admit]).
final class _Repeats {
  /// When the second it is counted in began, in milliseconds.
  int second = 0;

  /// How many more of it that second logs.
  int left = 0;

  /// How many were not logged since the last one that was.
  int suppressed = 0;

  /// When it was last logged with its stack trace.
  int tracedAt = 0;
}

/// The sources of no file: the JSON body shows none.
final class _NoSources implements SourceLocator {
  const _NoSources();

  @override
  List<String>? lines(Uri uri) => null;
}
