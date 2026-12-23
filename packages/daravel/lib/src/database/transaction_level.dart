import 'dart:async';

import 'package:meta/meta.dart';

/// The `DB.transaction`, nested or not, that a statement of a driver belongs
/// to, for a driver whose server goes on after an error (MySQL): what a body
/// left behind may wait for its turn in the driver, where the manager cannot
/// hold it back.
abstract interface class TransactionLevel {
  /// The level of the current zone; null outside `DB.transaction`.
  static TransactionLevel? get current =>
      Zone.current[zoneKey] as TransactionLevel?;

  /// Where a zone has it.
  static const Symbol zoneKey = #daravel.txScope;

  /// For a driver to call when a statement outside its transactions has waited
  /// (for a connection of the pool, for its turn): throws the error with which
  /// the `DB.transaction` around it, on another connection, was given up
  /// meanwhile. Nobody asks for the statement any more.
  static void throwIfGivenUp() {
    if (current case final GivenUpLevel level) {
      level.throwIfGivenUp();
    }
  }

  /// Whether nobody waits for the statement of this zone any more: the body
  /// has returned without it.
  bool get isLeftBehind;

  /// Notes that a statement left behind has failed with [error]. Called before
  /// the next one gets its turn.
  void failed(Object error, StackTrace stackTrace);

  /// Whether one has: the level rolls back, and nothing more of it may be
  /// sent. A statement that commits by itself (`ALTER TABLE`) would keep what
  /// came before it.
  bool get hasFailed;
}

/// The manager's own level, which knows whether its body was given up.
@internal
abstract interface class GivenUpLevel implements TransactionLevel {
  /// Throws the error it was given up with, if it was.
  void throwIfGivenUp();
}
