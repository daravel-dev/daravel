import 'package:meta/meta.dart' show internal;

/// An exception that is an answer whatever its status, so the exception
/// handler does not log it as unhandled: a denial, which Laravel's `Handler`
/// has in `$internalDontReport`.
@internal
abstract interface class ExpectedAnswer {}
