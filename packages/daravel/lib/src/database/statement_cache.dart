import 'package:meta/meta.dart';

/// What a driver has worked out for the statements it ran last, by their SQL:
/// the `ColumnTable` of a result, how its columns are read.
///
/// It holds at most twice [size] entries, and drops the ones that were not
/// used for the longest time, about [size] at once.
final class StatementCache<T extends Object> {
  /// A cache for [size] statements and up to as many older ones. Each that is
  /// let go is given to [dropped], once.
  StatementCache({this.size = 256, this._dropped})
    : assert(size > 0, 'room for one');

  /// Told of each entry that leaves the cache.
  final void Function(T value)? _dropped;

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
    final older = _older.remove(sql);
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
    final before = _recent[sql] ?? _older.remove(sql);
    if (_recent.length >= size && !_recent.containsKey(sql)) {
      final left = _older;
      _older = _recent;
      _recent = {};
      if (_dropped case final dropped?) {
        left.values.forEach(dropped);
      }
    }
    _recent[sql] = value;
    if (before != null && !identical(before, value)) {
      _dropped?.call(before);
    }
  }

  /// Lets go of what is kept for [sql].
  @internal
  void remove(String sql) {
    final value = _recent.remove(sql) ?? _older.remove(sql);
    if (value != null) {
      _dropped?.call(value);
    }
  }

  /// Lets go of everything.
  @internal
  void clear() {
    final all = values.toList();
    _recent = {};
    _older = {};
    if (_dropped case final dropped?) {
      all.forEach(dropped);
    }
  }

  /// What is kept.
  @internal
  Iterable<T> get values => _recent.values.followedBy(_older.values);
}
