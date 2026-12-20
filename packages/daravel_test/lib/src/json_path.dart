/// Where a dot-notation path leads in decoded JSON.
library;

/// The keys of an object a failure names at most.
const int _keysShown = 20;

/// The result of [resolveJsonPath]: the value at the path, or why there is
/// none.
final class JsonPathResolution {
  const JsonPathResolution._found(this.value) : failure = null;

  const JsonPathResolution._missing(String this.failure) : value = null;

  /// The value at the path when [found]; `null` otherwise, also when the
  /// path holds `null`.
  final Object? value;

  /// Why the path leads nowhere, naming the segment that failed and what
  /// was there instead; `null` when [found].
  final String? failure;

  /// Whether the path leads to a value, `null` included.
  bool get found => failure == null;
}

/// Resolves the dot-notation [path] (`data.items.0.id`) in [root]: a
/// segment is a key of an object or an index of a list.
///
/// It tells a present `null` from a missing key, an index out of range, a
/// segment that is not an index of a list and a segment under a value that
/// is neither an object nor a list.
JsonPathResolution resolveJsonPath(Object? root, String path) {
  Object? current = root;
  final segments = path.split('.');
  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    final at = i == 0 ? r'$' : segments.take(i).join('.');
    if (current is Map<Object?, Object?>) {
      if (!current.containsKey(segment)) {
        return JsonPathResolution._missing(
          'key [$segment] is missing at [$at] (${_keysOf(current)})',
        );
      }
      current = current[segment];
    } else if (current is List<Object?>) {
      final index = int.tryParse(segment);
      if (index == null) {
        return JsonPathResolution._missing(
          '[$segment] is not a list index at [$at] '
          '(list length ${current.length})',
        );
      }
      if (index < 0 || index >= current.length) {
        return JsonPathResolution._missing(
          'index [$segment] is out of range at [$at] '
          '(list length ${current.length})',
        );
      }
      current = current[index];
    } else {
      return JsonPathResolution._missing(
        '[$segment] cannot be read at [$at]: it is ${_kindOf(current)}, '
        'not an object or a list',
      );
    }
  }
  return JsonPathResolution._found(current);
}

String _keysOf(Map<Object?, Object?> map) {
  if (map.isEmpty) {
    return 'an empty object';
  }
  final shown = map.keys.take(_keysShown).join(', ');
  final more = map.length - _keysShown;
  return more > 0 ? 'keys there: $shown, and $more more' : 'keys there: $shown';
}

String _kindOf(Object? value) => switch (value) {
  null => 'null',
  String() => 'a string',
  num() => 'a number',
  bool() => 'a boolean',
  _ => 'a ${value.runtimeType}',
};
