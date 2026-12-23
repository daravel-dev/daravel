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

  /// For a driver to call right before it sends a statement outside its
  /// transactions, whatever that has waited for (a connection of the pool, its
  /// turn, something before the driver): throws the error with which the
  /// `DB.transaction` around it, on another connection, was given up
  /// meanwhile. Nobody asks for the statement any more.
  static void throwIfGivenUp() {
    // Not through [current]: each query of an application asks this, most of
    // them outside every transaction.
    final Object? level = Zone.current[zoneKey];
    if (level != null && level is GivenUpLevel) {
      level.throwIfGivenUp();
    }
  }

  /// The zone to call [throwIfGivenUp] in for a statement of the current one
  /// that is sent from another: it knows the level, and whether the statement
  /// is one that a body which was given up must still send
  /// (`CancellationToken.uncancellable`). Null outside every transaction.
  @internal
  static Zone? get zoneToAsk {
    final zone = Zone.current;
    return zone[zoneKey] == null ? null : zone;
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
