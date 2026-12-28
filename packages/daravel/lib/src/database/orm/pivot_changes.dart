import 'dart:collection';

import '../../foundation/secret_hash.dart';

/// The pivot rows a `BelongsToMany` change writes: the keys to attach and
/// the keys to detach; and the requested keys a `sync` finds attached.
typedef PivotChanges = ({
  List<Object?> attach,
  List<Object?> detach,
  List<Object?> kept,
});

/// The whole number that [text] is written as (`'1'`, not `'01'` or `' 1'`),
/// if it is one: PHP makes them one key of an array, and a database finds
/// the one by the other.
int? wholeNumber(String text) {
  if (text.length > _longestNumber.length) {
    return null; // Parsing it would read all of it.
  }
  final number = int.tryParse(text);
  return number != null && '$number' == text ? number : null;
}

const _longestNumber = '-9223372036854775808';

/// [keys] once each, in the order first given, by what they are compared by:
/// a text that is a [wholeNumber] by the number, a [BigInt] as its text, any
/// other key by itself. A client may write them, and choose many that want the
/// same places of a map.
Map<Object?, Object?> _once(List<Object?> keys) {
  final once = LinkedHashMap<Object?, Object?>(hashCode: newSecretHash());
  for (final key in keys) {
    once.putIfAbsent(_form(key), () => key);
  }
  return once;
}

Object? _form(Object? key) => switch (key) {
  String() => wholeNumber(key) ?? key,
  BigInt() => _form('$key'),
  _ => key,
};

/// What `sync` of [wanted] does to a pivot holding [current], as Laravel's
/// `sync`: each requested key once, in the order first given, attached
/// when it is not in [current]; when [detaching], the keys of [current]
/// that were not requested detached, in the order of [current]. `'1'` is
/// the key `1`, so the ids of a form are those of the table. Keys compare
/// through maps, so the work grows with the length of both lists, not with
/// their product.
PivotChanges pivotSyncChanges(
  List<Object?> wanted,
  List<Object?> current, {
  required bool detaching,
}) {
  final requested = _once(wanted);
  final present = _once(current);
  return (
    attach: [
      for (final MapEntry(key: form, value: id) in requested.entries)
        if (!present.containsKey(form)) id,
    ],
    detach: detaching
        ? [
            for (final id in current)
              if (!requested.containsKey(_form(id))) id,
          ]
        : const <Object?>[],
    kept: [
      for (final MapEntry(key: form, value: id) in requested.entries)
        if (present.containsKey(form)) id,
    ],
  );
}

/// What `toggle` of [wanted] does to a pivot holding [current], as
/// Laravel's `toggle`: the requested keys found in [current] detached, in
/// the order of [current]; the others attached once each, in the order
/// first given. Keys compare as in [pivotSyncChanges].
PivotChanges pivotToggleChanges(List<Object?> wanted, List<Object?> current) {
  final requested = _once(wanted);
  final present = _once(current);
  return (
    attach: [
      for (final MapEntry(key: form, value: id) in requested.entries)
        if (!present.containsKey(form)) id,
    ],
    detach: [
      for (final id in current)
        if (requested.containsKey(_form(id))) id,
    ],
    kept: const [],
  );
}
