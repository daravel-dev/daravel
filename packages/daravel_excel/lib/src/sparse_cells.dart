import 'dart:collection';
import 'dart:math' as math;

/// Puts the cells of a row together. The list that comes out holds little more
/// than the cells that there are, wherever they stand.
final class CellsBuilder {
  List<Object?> _all = [];
  int _filled = 0;

  /// The cells by column, once one stands far behind the others, and the
  /// length of the row.
  Map<int, Object?>? _some;
  int _length = 0;

  /// Sets the cell in [column], which may be one that was set before.
  void put(int column, Object value) {
    if (_some == null) {
      if (column >= _all.length) {
        if (column < 16 || column < 4 * (_filled + 1)) {
          // One at a time: a list that is given a length has no room for more,
          // and would be copied for each cell.
          while (_all.length <= column) {
            _all.add(null);
          }
        } else {
          _some = {
            for (final (column, cell) in filledCells(_all)) column: cell,
          };
          _length = _all.length;
        }
      }
    }
    if (_some case final some?) {
      some[column] = value;
      _length = math.max(_length, column + 1);
      return;
    }
    if (_all[column] == null) {
      _filled++;
    }
    _all[column] = value;
  }

  /// The row up to its last cell. The next one begins empty.
  List<Object?> take() {
    final cells = switch (_some) {
      final some? => SparseCells._(some, _length),
      null => _all,
    };
    _all = [];
    _filled = _length = 0;
    _some = null;
    return cells;
  }
}

/// The cells of [cells] that are not empty, in the order they were set.
Iterable<(int, Object)> filledCells(List<Object?> cells) sync* {
  if (cells is SparseCells) {
    if (cells._some case final some?) {
      for (final MapEntry(:key, :value) in some.entries) {
        yield (key, value!);
      }
      return;
    }
  }
  for (var column = 0; column < cells.length; column++) {
    if (cells[column] case final cell?) {
      yield (column, cell);
    }
  }
}

/// A row of which most is empty: a list like any other, with room for the
/// cells that are there. It takes room for all once it is changed.
final class SparseCells extends ListBase<Object?> {
  SparseCells._(this._some, this._length);

  Map<int, Object?>? _some;
  final int _length;
  List<Object?> _all = const [];

  List<Object?> _whole() {
    if (_some != null) {
      _all = List.of(this);
      _some = null;
    }
    return _all;
  }

  @override
  int get length => _some == null ? _all.length : _length;

  @override
  set length(int length) => _whole().length = length;

  @override
  Object? operator [](int index) {
    if (_some case final some?) {
      return some[IndexError.check(index, _length, indexable: this)];
    }
    return _all[index];
  }

  @override
  void operator []=(int index, Object? value) => _whole()[index] = value;

  @override
  void add(Object? element) => _whole().add(element);
}
