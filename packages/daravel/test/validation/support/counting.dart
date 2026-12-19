import 'dart:collection';

/// Counts the reads of the maps and lists it wraps, so a test can state how
/// the work on an input grows with the input without timing anything and
/// without a line of instrumentation in the code under test.
///
/// What a read is:
///
/// - on a map: `[]`, `containsKey`, and each key that `keys` yields. The
///   rest of the `Map` interface comes from [MapBase] and goes through
///   those three, so it is counted by them: `entries`, `values` and
///   `forEach` cost two reads for each entry (the key, then its value), a
///   spread (`{...map}`) the same;
/// - on a list: `[]`. Iteration, `first`, `contains`, a spread and every
///   loop over `length` go through it: one read for each element looked at.
///
/// What costs nothing: `length`, `isEmpty` and `isNotEmpty` (the size of a
/// container is known without looking at what it holds), and every write.
///
/// A wrapper counts the reads of the instance it is, nothing else. A new
/// map or list made from a wrapped one (`{...map}`, `[...list]`) costs the
/// reads of making it and is a plain container: reads of it are not
/// counted, reads of the wrapped containers it holds are.
final class ReadCounter {
  /// The reads so far.
  int reads = 0;

  /// [source] itself, counted: its values are left as they are.
  Map<String, Object?> map(Map<String, Object?> source) =>
      CountingMap(source, this);

  /// [source] itself, counted: its elements are left as they are.
  List<Object?> list(List<Object?> source) => CountingList(source, this);

  /// [source] with every map and list in it counted, at any depth: a new
  /// value of the same shape, so [source] stays a plain one. A map becomes a
  /// `Map<String, Object?>` and a list a `List<Object?>`, the types the
  /// validator tests for; any other value (a string, a number, an uploaded
  /// file) is itself.
  Object? wrap(Object? source) => switch (source) {
    CountingMap() || CountingList() => source,
    final Map<Object?, Object?> map => CountingMap({
      for (final MapEntry(:key, :value) in map.entries)
        key! as String: wrap(value),
    }, this),
    final List<Object?> list => CountingList([
      for (final item in list) wrap(item),
    ], this),
    _ => source,
  };

  /// Runs [body] without counting what it reads: for the test's own looks
  /// at a wrapped value while the code under test is being measured.
  T untracked<T>(T Function() body) {
    final before = reads;
    try {
      return body();
    } finally {
      reads = before;
    }
  }
}

/// A map whose reads a [ReadCounter] counts; see there for what a read is.
final class CountingMap extends MapBase<String, Object?> {
  /// [_source], counted by [_counter].
  CountingMap(this._source, this._counter);

  final Map<String, Object?> _source;
  final ReadCounter _counter;

  @override
  Object? operator [](Object? key) {
    _counter.reads++;
    return _source[key];
  }

  @override
  bool containsKey(Object? key) {
    _counter.reads++;
    return _source.containsKey(key);
  }

  @override
  void operator []=(String key, Object? value) => _source[key] = value;

  @override
  void clear() => _source.clear();

  @override
  Iterable<String> get keys => _source.keys.map((key) {
    _counter.reads++;
    return key;
  });

  @override
  Object? remove(Object? key) => _source.remove(key);

  @override
  int get length => _source.length;

  @override
  bool get isEmpty => _source.isEmpty;

  @override
  bool get isNotEmpty => _source.isNotEmpty;
}

/// A list whose reads a [ReadCounter] counts; see there for what a read is.
final class CountingList extends ListBase<Object?> {
  /// [_source], counted by [_counter].
  CountingList(this._source, this._counter);

  final List<Object?> _source;
  final ReadCounter _counter;

  @override
  int get length => _source.length;

  @override
  set length(int value) => _source.length = value;

  @override
  Object? operator [](int index) {
    _counter.reads++;
    return _source[index];
  }

  @override
  void operator []=(int index, Object? value) => _source[index] = value;
}

/// How many values [value] holds, at every depth: one for each entry of a
/// map and each element of a list, and what those hold. A string, a number
/// or any other single value holds none. Reads through a wrapper are
/// counted like any other, so call it on the plain value or inside
/// [ReadCounter.untracked].
int nodeCount(Object? value) {
  var nodes = 0;
  final pending = <Object?>[value];
  while (pending.isNotEmpty) {
    switch (pending.removeLast()) {
      case final Map<Object?, Object?> map:
        nodes += map.length;
        pending.addAll(map.values);
      case final List<Object?> list:
        nodes += list.length;
        pending.addAll(list);
      default:
    }
  }
  return nodes;
}
