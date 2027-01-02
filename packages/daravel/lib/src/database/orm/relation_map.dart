import 'dart:collection';

import 'package:meta/meta.dart';

/// The loaded relations of a model by name. Most have none or one, each of
/// the fifty chirps of a page its author: that one stands in two fields, and
/// an ordinary map is made for the second.
@internal
final class RelationMap extends MapBase<String, Object?> {
  /// No relation yet.
  RelationMap();

  /// A copy of [other].
  RelationMap.of(RelationMap other)
    : _name = other._name,
      _value = other._value,
      _map = switch (other._map) {
        null => null,
        final map => Map<String, Object?>.of(map),
      };

  String? _name;
  Object? _value;

  /// All of them, once there were two; [_name] is null then.
  Map<String, Object?>? _map;

  /// The name of the relation when it is the only one, whose value [first]
  /// is; null for none and for more, or once there were more.
  String? get only => _name;

  /// The value of [only].
  Object? get first => _value;

  Map<String, Object?> get _all {
    if (_map case final map?) {
      return map;
    }
    final name = _name;
    final map = _map = <String, Object?>{?name: _value};
    _name = null;
    _value = null;
    return map;
  }

  @override
  Object? operator [](Object? key) {
    final name = _name;
    if (name == null) {
      final map = _map;
      return map == null ? null : map[key];
    }
    return key == name ? _value : null;
  }

  @override
  void operator []=(String key, Object? value) {
    final name = _name;
    if (_map == null && (name == null || name == key)) {
      _name = key;
      _value = value;
      return;
    }
    _all[key] = value;
  }

  @override
  bool containsKey(Object? key) {
    final name = _name;
    return name == null ? _map?.containsKey(key) ?? false : key == name;
  }

  @override
  Object? remove(Object? key) => containsKey(key) ? _all.remove(key) : null;

  @override
  void clear() {
    _name = null;
    _value = null;
    _map = null;
  }

  @override
  Iterable<String> get keys => switch (_name) {
    null => _map?.keys ?? const [],
    final name => [name],
  };

  @override
  void forEach(void Function(String key, Object? value) action) {
    if (_name case final name?) {
      action(name, _value);
    } else {
      _map?.forEach(action);
    }
  }

  @override
  int get length => _name == null ? _map?.length ?? 0 : 1;

  @override
  bool get isEmpty => length == 0;

  @override
  bool get isNotEmpty => length != 0;
}
