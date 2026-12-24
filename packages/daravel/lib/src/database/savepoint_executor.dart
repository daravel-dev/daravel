import 'package:meta/meta.dart';

import 'query_executor.dart';

/// A transaction's executor that is told which savepoints are those of
/// `DB.transaction`, and not left to guess it by the text of a statement, which
/// an application may send as well. Daravel's PostgreSQL client sends them with
/// the statement that comes next; the MySQL driver knows what became of them
/// when a `CREATE` has committed.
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
  /// Whether nothing of it can be saved yet. False from the moment a statement
  /// is sent that may end it (`TransactionEffect.of` tells), for its answer may
  /// be lost; true again only once an answer has proved that the first
  /// transaction, and not one begun since, is still open. The driver's own
  /// `COMMIT` or `ROLLBACK` at the end does not count.
  bool get isStillOpen;

  /// Whether it has ended as far as an answer says, or the text of a statement
  /// that was sent and that nothing has disproved (`TransactionEffect.commits`):
  /// what came before is saved, and the body must not run again. False for
  /// what only cannot be ruled out, such as the call of a procedure, for which
  /// [isStillOpen] is false.
  bool get hasEnded;
}

/// The executor of a transaction whose driver sees how the body ended it, by
/// what the server answered and not by the text that was sent.
@internal
abstract interface class SeenEnd {
  /// The last end so far.
  BodyEnd get bodyEnd;
}

/// See [SeenEnd].
enum BodyEnd {
  /// The body has not ended the transaction.
  none,

  /// What was open is saved.
  saved,

  /// It was rolled back, also at a `COMMIT`.
  rolledBack,

  /// This client is not told.
  unseen,
}
