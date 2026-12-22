import 'package:daravel/daravel.dart';

/// The routes that were named already.
final Expando<bool> _warned = Expando<bool>('idempotentSessionRoute');

/// Logs, once for each route, that the handler of a `.idempotent()` route
/// gives the session another user or id while its answer is being kept for a
/// repeat. The cookie of the new session is not part of that answer, so
/// whoever lost the first one is told "logged in" and is not. Only a
/// warning: a checkout that also logs in must still not run twice.
void warnOfIdempotentRoute() {
  final request = AuthScope.request();
  final route = request?.route;
  if (request == null ||
      route == null ||
      request.attributes[IdempotentMiddleware.runningAttribute] != true ||
      _warned[route] == true) {
    return;
  }
  _warned[route] = true;
  Log.logger.warning(
    '${request.methodText} ${route.path} has idempotent(), and its handler '
    'logged a user in or out, or gave the session a new id. A repeat with '
    'the same Idempotency-Key gets the stored answer without the new '
    'session. Take .idempotent() off a route whose result is the session '
    '(login, logout, two-factor).',
  );
}
