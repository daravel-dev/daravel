import '../database/orm/model.dart';

/// Walks a dot path already split by the caller, shared by dataGet and pluck.
Object? readDataPath(
  Object? target,
  List<String> segments, [
  Object? fallback,
]) {
  Object? current = target;
  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    switch (current) {
      case final Map<Object?, Object?> map:
        current = map[segment];
        // Only a non-null fallback can distinguish a missing key from
        // a stored null. A non-null value already proves the key exists.
        if (current == null && fallback != null && !map.containsKey(segment)) {
          return fallback;
        }
      case final List<Object?> list:
        final index = int.tryParse(segment);
        if (index == null || index < 0 || index >= list.length) {
          return fallback;
        }
        current = list[index];
      case final Model model:
        current = model.toMap()[segment];
        if (current == null) {
          return fallback;
        }
      default:
        return fallback;
    }
  }
  return current;
}
