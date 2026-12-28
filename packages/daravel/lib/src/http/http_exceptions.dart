import '../foundation/exceptions.dart';
import '../foundation/retry_after.dart';
import 'request.dart';
import 'response.dart';

/// An exception that maps directly to an HTTP response (ADR-009).
class HttpException extends DaravelException {
  /// An HTTP error with `statusCode` and a message; the exception handler
  /// turns it into the response.
  const HttpException(
    this.status,
    String message, {
    this.headers = const <String, String>{},
  }) : super(message);

  /// HTTP status code.
  final int status;

  /// Extra headers to send with the rendered response.
  final Map<String, String> headers;

  /// Whether the default renderer writes the body pretty-printed, as
  /// Laravel's `Handler::prepareJsonResponse` does for every HTTP error
  /// (`JSON_PRETTY_PRINT`). `AuthenticationException` overrides it: Laravel
  /// answers that one with a plain `response()->json`.
  bool get prettyJson => true;

  /// The response for [request] when this exception makes its own (as a
  /// Laravel exception with a `render` method does), or `null` for the
  /// default JSON body. The default renderer asks it after the renderers
  /// registered with `ExceptionHandler.render`.
  Response? render(Request request) => null;
}

/// A 400 Bad Request.
final class BadRequestHttpException extends HttpException {
  /// A 400 with [message].
  const BadRequestHttpException([String message = 'Bad Request'])
    : super(400, message);
}

/// A 401: the request is not authenticated.
final class UnauthorizedHttpException extends HttpException {
  /// A 401 with [message] (`Unauthenticated.`).
  const UnauthorizedHttpException([String message = 'Unauthenticated.'])
    : super(401, message);
}

/// A 403: the user may not do this.
final class ForbiddenHttpException extends HttpException {
  /// A 403 with a message (`This action is unauthorized.`).
  const ForbiddenHttpException([
    String message = 'This action is unauthorized.',
  ]) : super(403, message);
}

/// A 404 Not Found.
final class NotFoundHttpException extends HttpException {
  /// A 404 with [message].
  const NotFoundHttpException([String message = '']) : super(404, message);
}

/// A 405: the route exists, but not for this method.
final class MethodNotAllowedHttpException extends HttpException {
  /// A 405 listing the [allowedMethods] in its `Allow` header.
  MethodNotAllowedHttpException(this.allowedMethods, String message)
    : super(
        405,
        message,
        headers: <String, String>{'allow': allowedMethods.join(', ')},
      );

  /// Methods that are supported for the requested path.
  final List<String> allowedMethods;
}

/// A 413: the body is larger than allowed.
final class PayloadTooLargeHttpException extends HttpException {
  /// A 413 with a message.
  const PayloadTooLargeHttpException([
    String message = 'The POST data is too large.',
  ]) : super(413, message);
}

/// The client closed its connection, or the connection failed, before the
/// body of its request had arrived. A body that arrived but cannot be
/// parsed is not this: that is a [BadRequestHttpException].
///
/// No response reaches that client, so the status (499, "client closed
/// request", as nginx logs it) is for the access log and the metrics only.
/// It is not a server error: the exception handler logs it at info level,
/// and a reporter that skips an [HttpException] below 500 skips it too.
final class ClientDisconnectedException extends HttpException {
  /// A 499 with [message]; [cause] is what the connection reported.
  const ClientDisconnectedException([
    String message = 'Client Closed Request',
    this.cause,
  ]) : super(499, message);

  /// What the connection reported (an `IOException` of `dart:io`), if known.
  final Object? cause;
}

/// A 503: the application cannot serve the request now.
final class ServiceUnavailableHttpException extends HttpException {
  /// A 503 with a message; [cause] is why, for the log.
  const ServiceUnavailableHttpException([
    String message = 'Service Unavailable',
    this.cause,
  ]) : super(503, message);

  /// What [ask] gives, or this exception with the error [ask] failed with
  /// as its [cause]. For what a request cannot do without (the store of a
  /// session, of a revocation): not to know it is neither a "no" nor a bug
  /// of the request, and the client may try again.
  static Future<T> guard<T>(Future<T> Function() ask) async {
    try {
      return await ask();
    } on ServiceUnavailableHttpException {
      rethrow;
    } on Exception catch (error, stack) {
      Error.throwWithStackTrace(
        ServiceUnavailableHttpException('Service Unavailable', error),
        stack,
      );
    }
  }

  /// The error behind it (a cache or a database that is gone), if one is
  /// known. It is part of [toString], so the log names it; the response
  /// carries [message] only.
  final Object? cause;

  /// `retry-after`, 1 to 3 seconds, when a [cause] is known: what is gone may
  /// be back by then. A renderer that passes the headers on sends it.
  @override
  Map<String, String> get headers => cause == null
      ? super.headers
      : {'retry-after': ?RetryAfterSpread.headersFor(this)['Retry-After']};

  @override
  String toString() =>
      cause == null ? super.toString() : '${super.toString()} ($cause)';
}

/// Standard reason phrases used when aborting without a custom message.
const Map<int, String> reasonPhrases = <int, String>{
  400: 'Bad Request',
  401: 'Unauthorized',
  402: 'Payment Required',
  403: 'Forbidden',
  404: 'Not Found',
  405: 'Method Not Allowed',
  406: 'Not Acceptable',
  408: 'Request Timeout',
  409: 'Conflict',
  410: 'Gone',
  412: 'Precondition Failed',
  413: 'Payload Too Large',
  415: 'Unsupported Media Type',
  418: "I'm a teapot",
  419: 'Page Expired',
  422: 'Unprocessable Content',
  423: 'Locked',
  424: 'Failed Dependency',
  428: 'Precondition Required',
  429: 'Too Many Requests',
  451: 'Unavailable For Legal Reasons',
  500: 'Internal Server Error',
  501: 'Not Implemented',
  502: 'Bad Gateway',
  503: 'Service Unavailable',
  504: 'Gateway Timeout',
};

/// Throws an [HttpException] with [status] (Laravel's `abort()` helper).
///
/// Like Laravel, the JSON message is empty unless [message] is given.
Never abort(
  int status, [
  String? message,
  Map<String, String> headers = const <String, String>{},
]) => throw HttpException(status, message ?? '', headers: headers);

/// Aborts with [status] when [condition] is true (`abort_if()`).
void abortIf(
  bool condition,
  int status, [
  String? message,
  Map<String, String> headers = const <String, String>{},
]) {
  if (condition) {
    abort(status, message, headers);
  }
}

/// Aborts with [status] unless [condition] is true (`abort_unless()`).
void abortUnless(
  bool condition,
  int status, [
  String? message,
  Map<String, String> headers = const <String, String>{},
]) {
  if (!condition) {
    abort(status, message, headers);
  }
}
