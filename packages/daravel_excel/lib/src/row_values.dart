import 'dart:collection';
import 'dart:math' as math;

import 'names.dart';
import 'sparse_cells.dart';

/// The keys that the heading row gives to the columns of a sheet. A column
/// without a heading has its index as its key.
final class Headings {
  /// The headings of a row with [cells], each made a key by [keyOf]. Those
  /// that collide are a [FormatException].
  factory Headings(
    List<Object?> cells,
    String Function(Object? cell, int column) keyOf,
  ) {
    final names = CellsBuilder();
    final places = HeadingPlaces();
    final first = <String, int>{};
    final last = <String, int>{};
    var distinct = true;
    for (final (column, cell) in filledCells(cells)) {
      final name = keyOf(cell, column);
      final index = _indexOf(name);
      if (index == column) {
        continue;
      }
      names.put(column, name);
      final before = last[name];
      if (before == null) {
        places.add(name);
      }
      if (before != null || index >= 0) {
        distinct = false;
      }
      first[name] = math.min(first[name] ?? column, column);
      last[name] = math.max(before ?? column, column);
    }
    final width = cells.length;
    final named = names.take();
    var keys = width;
    final beyond = <int>[];
    if (!distinct) {
      keys += first.length - filledCells(named).length;
      for (final name in first.keys) {
        final index = _indexOf(name);
        if (index >= width) {
          beyond.add(index);
        } else if (index >= 0 &&
            (index >= named.length || named[index] == null)) {
          keys--;
        }
      }
      beyond.sort();
    }
    return Headings._(width, named, first, last, distinct, keys, beyond);
  }

  const Headings._(
    this._width,
    this._names,
    this._first,
    this._last,
    this._distinct,
    this._keys,
    this._beyond,
  );

  /// No heading row: each key is an index.
  static const Headings none = Headings._(0, [], {}, {}, true, 0, []);

  /// How many columns the heading row has.
  final int _width;

  /// The key of each column that has one of its own.
  final List<Object?> _names;

  String? _nameOf(int column) =>
      column < _names.length ? _names[column] as String? : null;

  /// The first and the last column with a key.
  final Map<String, int> _first;
  final Map<String, int> _last;

  /// Whether no two columns can have the same key.
  final bool _distinct;

  /// How many keys the columns of the heading row have, and the headings that
  /// are the index of a column behind it, in order.
  final int _keys;
  final List<int> _beyond;

  /// How many keys a row of [length] cells has.
  int _keysOf(int length) => length <= _width
      ? _keys
      : _keys +
            length -
            _width -
            _beyond.takeWhile((index) => index < length).length;

  /// The column that has [key] as its index, or -1.
  static int _indexOf(String key) {
    if (key.isEmpty || key.length > 15) {
      return -1;
    }
    for (var i = 0; i < key.length; i++) {
      final c = key.codeUnitAt(i);
      if (c < 0x30 || c > 0x39) {
        return -1;
      }
    }
    return key.length > 1 && key.codeUnitAt(0) == 0x30 ? -1 : int.parse(key);
  }
}

/// The cells of a row by the key of their column: a map that an application
/// may change, with a key for each heading, `null` where the row has no cell.
///
/// The headings are those of the sheet, and only the cells of the row are kept
/// here. A map with an entry for each heading would make an empty row as large
/// as the heading row is wide.
final class RowValues extends MapBase<String, Object?> {
  /// The [_cells] of a row under the [_headings]. Neither is copied.
  RowValues(this._headings, this._cells);

  Headings _headings;
  List<Object?> _cells;

  /// What was changed since: the values of keys that the row had, the keys it
  /// had not, and the ones taken away.
  Map<String, Object?>? _changed;
  Map<String, Object?>? _added;
  Set<String>? _removed;

  int get _width => math.max(_headings._width, _cells.length);

  /// The column whose value [key] has, the last one of several, or -1.
  int _columnOf(String key) {
    final named = _headings._last[key] ?? -1;
    final index = Headings._indexOf(key);
    return index > named && _isPlain(index) ? index : named;
  }

  /// Whether the column [index] is there and has its index as its key.
  bool _isPlain(int index) =>
      index >= 0 && index < _width && _headings._nameOf(index) == null;

  bool _has(String key) =>
      _columnOf(key) >= 0 && !(_removed?.contains(key) ?? false);

  /// The keys of the columns, each where it comes first.
  Iterable<String> get _columnKeys sync* {
    for (var column = 0; column < _width; column++) {
      final key = _headings._nameOf(column) ?? '$column';
      if (!_headings._distinct) {
        final index = Headings._indexOf(key);
        if ((_headings._first[key] ?? column) < column ||
            index < column && _isPlain(index)) {
          continue;
        }
      }
      if (!(_removed?.contains(key) ?? false)) {
        yield key;
      }
    }
  }

  @override
  Iterable<String> get keys => _Keys(this);

  @override
  int get length =>
      _headings._keysOf(_cells.length) -
      (_removed?.length ?? 0) +
      (_added?.length ?? 0);

  @override
  bool get isEmpty => length == 0;

  @override
  bool get isNotEmpty => length != 0;

  @override
  bool containsKey(Object? key) =>
      key is String && ((_added?.containsKey(key) ?? false) || _has(key));

  @override
  Object? operator [](Object? key) {
    if (key is! String) {
      return null;
    }
    if (_added case final added? when added.containsKey(key)) {
      return added[key];
    }
    if (_changed case final changed? when changed.containsKey(key)) {
      return changed[key];
    }
    final column = _columnOf(key);
    return column < 0 ||
            column >= _cells.length ||
            (_removed?.contains(key) ?? false)
        ? null
        : _cells[column];
  }

  @override
  void operator []=(String key, Object? value) {
    if (_has(key)) {
      (_changed ??= {})[key] = value;
    } else {
      (_added ??= {})[key] = value;
    }
  }

  @override
  Object? remove(Object? key) {
    if (key is! String) {
      return null;
    }
    if (_added case final added? when added.containsKey(key)) {
      return added.remove(key);
    }
    if (!_has(key)) {
      return null;
    }
    final value = this[key];
    _changed?.remove(key);
    (_removed ??= {}).add(key);
    return value;
  }

  @override
  void clear() {
    _headings = Headings.none;
    _cells = const [];
    _changed = _added = null;
    _removed = null;
  }
}

/// The keys of a [RowValues], which are counted and looked up without going
/// through all of them.
final class _Keys extends Iterable<String> {
  _Keys(this._row);

  final RowValues _row;

  @override
  Iterator<String> get iterator => switch (_row._added) {
    final added? => _row._columnKeys.followedBy(added.keys).iterator,
    null => _row._columnKeys.iterator,
  };

  @override
  int get length => _row.length;

  @override
  bool get isEmpty => _row.isEmpty;

  @override
  bool contains(Object? element) => _row.containsKey(element);
}
