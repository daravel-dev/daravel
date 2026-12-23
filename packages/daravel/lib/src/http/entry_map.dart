import 'dart:collection';

import 'package:meta/meta.dart';

/// A map made to be written as JSON: its entries one behind the other. It is
/// read through once in most cases, and hashes nothing for that; the first
/// lookup, or a write, makes it an ordinary map, in the same order.
final class EntryMap extends MapBase<String, Object?> {
  /// The first [_used] places of [_flat]: a key, its value, the next key.
  /// No key is there twice.
  EntryMap(List<Object?> flat, this._used) : _flat = flat;

  List<Object?>? _flat;
  final int _used;
  late final Map<String, Object?> _own;

  /// The entries as they were given, or null once there is a map; nobody
  /// writes to the list, so it can be walked while the map changes.
  @internal
  List<Object?>? get flat => _flat;

  /// How much of [flat] is used.
  @internal
  int get used => _used;

  Map<String, Object?> get _map {
    final flat = _flat;
    if (flat != null) {
      _own = {
        for (var i = 0; i < _used; i += 2) flat[i]! as String: flat[i + 1],
      };
      _flat = null;
    }
    return _own;
  }

  @override
  Object? operator [](Object? key) => _map[key];

  @override
  void operator []=(String key, Object? value) => _map[key] = value;

  @override
  Object? remove(Object? key) => _map.remove(key);

  @override
  void clear() => _map.clear();

  @override
  bool containsKey(Object? key) => _map.containsKey(key);

  @override
  Iterable<String> get keys => _map.keys;

  @override
  Iterable<Object?> get values => _map.values;

  @override
  Iterable<MapEntry<String, Object?>> get entries => _map.entries;

  @override
  void forEach(void Function(String key, Object? value) action) =>
      _map.forEach(action);

  @override
  int get length => _flat == null ? _own.length : _used >> 1;

  @override
  bool get isEmpty => length == 0;

  @override
  bool get isNotEmpty => length != 0;
}
