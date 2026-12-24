import '../query_executor.dart' show SqlDialect;
import 'sql_effect.dart';

/// What a statement can do to the transaction it is sent in, as its text says:
/// what a driver needs for `OpenTransaction`. Careful in one direction: what
/// cannot be read for certain may have ended it and begun another.
///
/// A driver notes it when the statement is sent, for its answer may be lost.
enum TransactionEffect {
  /// The transaction is as open after it as before.
  none,

  /// A `ROLLBACK`: nothing of the transaction is saved by it, but what is sent
  /// after it may be, at once.
  rollsBack,

  /// It may commit, and begins no other: an answer that says that a
  /// transaction is open speaks of the first, in a session that opens none by
  /// itself.
  mayCommit,

  /// It may commit and begin another (`COMMIT AND CHAIN`, a script with both):
  /// that a transaction is open after it says nothing of the first.
  mayReplace,

  /// The text does not say it: a procedure of MySQL, a statement this does not
  /// know or cannot read. It may do what [mayReplace] does, and seldom does.
  unknown;

  /// That of [sql], one statement, or with [isScript] any number of them.
  factory TransactionEffect.of(
    String sql,
    SqlDialect dialect, {
    required bool isScript,
  }) => SqlEffect.onTransaction(sql, dialect, isScript: isScript);

  /// Whether something of the transaction may be saved by it.
  bool get maySave => commits || this == unknown;

  /// Whether the text says that it commits.
  bool get commits => this == mayCommit || this == mayReplace;
}
