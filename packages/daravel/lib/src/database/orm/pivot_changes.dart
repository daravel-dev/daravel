import 'dart:collection';

import '../../foundation/secret_hash.dart';

/// The pivot rows a `BelongsToMany` change writes: the keys to attach and
/// the keys to detach; and the requested keys a `sync` finds attached.
typedef PivotChanges = ({
  List<Object?> attach,
  List<Object?> detach,
  List<Object?> kept,
});

/// [keys] once each, in the order first given. A client may write them, and
/// choose many that want the same places of a set.
Set<Object?> _setOf(List<Object?> keys) =>
    LinkedHashSet(hashCode: newSecretHash())..addAll(keys);

/// What `sync` of [wanted] does to a pivot holding [current], as Laravel's
/// `sync`: each requested key once, in the order first given, attached
/// when it is not in [current]; when [detaching], the keys of [current]
/// that were not requested detached, in the order of [current]. Keys
/// compare with `==` (`1` and `'1'` are two keys), through sets, so the
/// work grows with the length of both lists, not with their product.
PivotChanges pivotSyncChanges(
  List<Object?> wanted,
  List<Object?> current, {
  required bool detaching,
}) {
  final requested = _setOf(wanted);
  final present = _setOf(current);
  return (
    attach: [
      for (final id in requested)
        if (!present.contains(id)) id,
    ],
    detach: detaching
        ? [
            for (final id in current)
              if (!requested.contains(id)) id,
          ]
        : const <Object?>[],
    kept: [
      for (final id in requested)
        if (present.contains(id)) id,
    ],
  );
}

/// What `toggle` of [wanted] does to a pivot holding [current], as
/// Laravel's `toggle`: the requested keys found in [current] detached, in
/// the order of [current]; the others attached once each, in the order
/// first given. Keys compare as in [pivotSyncChanges].
PivotChanges pivotToggleChanges(List<Object?> wanted, List<Object?> current) {
  final requested = _setOf(wanted);
  final present = _setOf(current);
  return (
    attach: [
      for (final id in requested)
        if (!present.contains(id)) id,
    ],
    detach: [
      for (final id in current)
        if (requested.contains(id)) id,
    ],
    kept: const [],
  );
}
