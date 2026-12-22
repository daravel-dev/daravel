import 'http_exceptions.dart';

/// The answer to a request while the application is down for maintenance,
/// as somebody asked: the exception handler does not log it. Not exported.
final class MaintenanceHttpException extends HttpException {
  /// An answer with [status] (503 unless the `down` payload names another).
  const MaintenanceHttpException(super.status, super.message, {super.headers});
}
