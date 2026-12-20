/// `http_build_query(..., PHP_QUERY_RFC3986)`: `null` leaves a key out, and
/// booleans are 1 and 0.
String encodePhpQuery(Map<String, Object?> values) {
  final pairs = <String>[];
  void add(String key, Object? value) {
    switch (value) {
      case null:
        return;
      case final Map<Object?, Object?> map:
        for (final MapEntry(key: child, :value) in map.entries) {
          add('$key[$child]', value);
        }
      case final List<Object?> list:
        for (final (index, item) in list.indexed) {
          add('$key[$index]', item);
        }
      case final bool flag:
        pairs.add('${Uri.encodeComponent(key)}=${flag ? 1 : 0}');
      default:
        pairs.add(
          '${Uri.encodeComponent(key)}=${Uri.encodeComponent('$value')}',
        );
    }
  }

  values.forEach(add);
  return pairs.join('&');
}
