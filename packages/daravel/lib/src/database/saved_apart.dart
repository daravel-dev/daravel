import 'dart:collection';

import 'package:meta/meta.dart';

import '../foundation/container.dart';
import '../http/http_exceptions.dart' show ServiceUnavailableHttpException;
import 'query_executor.dart';

/// What is saved, or may be, although a transaction around it rolls back:
/// noted when it happens, for the error of it may be caught, or shown as
/// another one. Kept for each transaction and for each scope (a request, a
/// job).
@internal
final class SavedApart {
  /// Whether a write or a COMMIT may have happened: its answer was lost.
  bool isUnknown = false;

  /// Whether something was saved on another connection within a transaction.
  bool isSaved = false;

  /// Whether work after a commit failed.
  bool isLate = false;

  /// Whether a rollback does not take back all that was done.
  bool get outlastsRollback => isUnknown || isSaved;

  static final Expando<SavedApart> _scopes = Expando<SavedApart>();

  /// What is noted of [scope]; null for nothing.
  static SavedApart? of(Scope? scope) => scope == null ? null : _scopes[scope];

  /// Notes with [note] in every scope around: a job of the `sync` queue has
  /// its own within that of its request.
  static void everywhere(void Function(SavedApart apart) note) {
    Scope? last;
    for (final scope in Scope.around) {
      if (!identical(scope, last)) {
        last = scope;
        note(_scopes[scope] ??= SavedApart());
      }
    }
  }
}

/// [error] and what it is around, as far as that can be told, from the
/// outside in. Each once: an error may name one around it as its cause.
@internal
Iterable<Object> causesOf(Object error) sync* {
  final seen = HashSet<Object>.identity();
  Object? one = error;
  while (one != null && seen.add(one)) {
    yield one;
    one = switch (one) {
      TransactionFailure(:final cause) => cause,
      LostTransaction(:final cause) => cause,
      ServiceUnavailableHttpException(:final cause) => cause,
      QueryException(:final previous) => previous,
      _ => null,
    };
  }
}
