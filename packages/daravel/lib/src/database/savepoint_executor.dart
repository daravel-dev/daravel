import 'package:meta/meta.dart';

import 'query_executor.dart';

/// A transaction's executor that sets savepoints in its own way: Daravel's
/// PostgreSQL client sends them with the statement that comes next.
@internal
abstract interface class SavepointExecutor {
  /// `SAVEPOINT` [name].
  Future<void> savepoint(String name);

  /// `RELEASE SAVEPOINT` [name].
  Future<void> releaseSavepoint(String name);

  /// `ROLLBACK TO SAVEPOINT` [name], which nobody uses after it.
  Future<void> rollbackToSavepoint(String name);

  /// Sets [name] on [executor], as a statement where it has no other way.
  static Future<void> set(QueryExecutor executor, String name) =>
      executor is SavepointExecutor
      ? (executor as SavepointExecutor).savepoint(name)
      : executor.execute('SAVEPOINT $name');

  /// Releases [name] on [executor], as [set].
  static Future<void> release(QueryExecutor executor, String name) =>
      executor is SavepointExecutor
      ? (executor as SavepointExecutor).releaseSavepoint(name)
      : executor.execute('RELEASE SAVEPOINT $name');

  /// Goes back to [name] on [executor], as [set].
  static Future<void> rollbackTo(QueryExecutor executor, String name) =>
      executor is SavepointExecutor
      ? (executor as SavepointExecutor).rollbackToSavepoint(name)
      : executor.execute('ROLLBACK TO SAVEPOINT $name');
}

/// The executor of a transaction whose driver knows whether the server still
/// has that transaction: a `COMMIT` in SQL of the application ends it, on MySQL
/// a change of the schema does, and what follows is saved at once.
abstract interface class OpenTransaction {
  /// Whether it was open after the last answer of the server; false also when
  /// that is in doubt.
  bool get isStillOpen;
}
