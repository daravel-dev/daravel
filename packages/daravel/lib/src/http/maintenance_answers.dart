import 'http_exceptions.dart';

/// The 503 answers of maintenance mode, by their exception: asked for with
/// `down`, not failures to log, one for every request while it lasts.
final Expando<bool> maintenanceAnswers = Expando('maintenance answers');

/// [error], known to the exception handler as an answer of maintenance mode.
HttpException maintenanceAnswer(HttpException error) {
  maintenanceAnswers[error] = true;
  return error;
}
