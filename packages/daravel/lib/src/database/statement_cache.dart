/// What a driver has worked out for the statements it ran last, by their SQL:
/// the `ColumnTable` of a result, how its columns are read.
///
/// It holds at most twice [size] entries, and drops the ones that were not
/// used for the longest time, about [size] at once.
final class StatementCache<T extends Object> {
  /// A cache for [size] statements and up to as many older ones.
  StatementCache({this.size = 256}) : assert(size > 0, 'room for one');

  /// The number of statements after which the older ones are dropped.
  final int size;

  /// SQL longer than this is not kept: it is mostly a list of values or
  /// placeholders whose length differs from call to call.
  static const int longestSql = 8 * 1024;

  Map<String, T> _recent = {};
  Map<String, T> _older = {};

  /// What was kept for [sql], or null.
  T? operator [](String sql) {
    final recent = _recent[sql];
    if (recent != null) {
      return recent;
    }
    final older = _older[sql];
    if (older != null) {
      this[sql] = older;
    }
    return older;
  }

  /// Keeps [value] for [sql], in place of what was there.
  void operator []=(String sql, T value) {
    if (sql.length > longestSql) {
      return;
    }
    if (_recent.length >= size && !_recent.containsKey(sql)) {
      _older = _recent;
      _recent = {};
    }
    _recent[sql] = value;
  }
}
