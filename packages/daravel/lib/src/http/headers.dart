import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../foundation/loggable.dart';

/// Case-insensitive, multi-value HTTP header collection.
final class Headers implements Loggable {
  /// Creates headers from a map whose values are `String` or `List<String>`.
  Headers([Map<String, Object>? initial])
    : _values = <String, List<String>>{},
      _sharesLists = false {
    initial?.forEach((name, value) {
      if (value is List<String>) {
        for (final entry in value) {
          add(name, entry);
        }
      } else {
        set(name, '$value');
      }
    });
  }

  /// Copies the headers of a `dart:io` request/response.
  ///
  /// dart:io's parser has lower-cased and checked every name already, so
  /// a name that is a lower-case token is taken as it is (one pass over
  /// its code units, nothing allocated); any other is checked and
  /// lower-cased as [add] does, for headers that come from elsewhere. The
  /// values are copied a list per name and checked for CR, LF and NUL;
  /// a name with no value is left out, so [has] stays false for it.
  factory Headers.fromHttpHeaders(HttpHeaders headers) {
    final result = Headers();
    final values = result._values;
    headers.forEach((name, list) {
      if (list.isEmpty) {
        return; // A name without a value is absent, as in dart:io.
      }
      final key = _isLowerToken(name) ? name : _checkName(name);
      final copy = List<String>.of(list);
      for (var i = 0; i < copy.length; i++) {
        _checkValue(key, copy[i]);
      }
      final existing = values[key];
      if (existing == null) {
        values[key] = copy;
      } else {
        existing.addAll(copy);
      }
    });
    return result;
  }

  Headers._shared(Map<String, List<String>> values)
    : _values = Map<String, List<String>>.of(values),
      _sharesLists = true;

  /// The values by lower-cased name; no list is empty.
  final Map<String, List<String>> _values;

  /// Whether a list of [_values] may be in another [Headers] too ([copy]):
  /// it is then replaced, never changed.
  bool _sharesLists;

  /// Whether the lists were handed out ([entries]) and may be changed by
  /// whoever holds one: a [copy] then takes its own.
  bool _handedOut = false;

  /// Whether this is a copy of one whose lists were handed out.
  bool _copiedAfterwards = false;

  /// First value of [name], or `null`.
  String? operator [](String name) => first(name);

  /// First value of [name], or `null`.
  String? first(String name) {
    final values = valuesOf(name);
    return values == null || values.isEmpty ? null : values.first;
  }

  /// The list of [name] itself, null when absent: only to be read. A name
  /// in lower case, as nearly every caller writes it, is found as it is.
  @internal
  List<String>? valuesOf(String name) {
    final values = _values[name];
    if (values != null || _isLowerToken(name)) {
      return values;
    }
    return _values[name.toLowerCase()];
  }

  /// All values of [name] (empty when absent).
  List<String> all(String name) => switch (valuesOf(name)) {
    null => const <String>[],
    final values => List.unmodifiable(values),
  };

  /// Whether [name] is present.
  bool has(String name) => valuesOf(name) != null;

  /// Replaces all values of [name] with [value].
  ///
  /// Throws [ArgumentError] for header injection attempts: names that are
  /// not RFC 9110 tokens and values containing CR, LF or NUL.
  void set(String name, String value) =>
      _values[_checkName(name)] = <String>[_checkValue(name, value)];

  /// Appends [value] to [name] (validated like [set]).
  void add(String name, String value) {
    final key = _checkName(name);
    _checkValue(name, value);
    final values = _values[key];
    if (values == null) {
      _values[key] = <String>[value];
    } else if (_sharesLists) {
      _values[key] = <String>[...values, value];
    } else {
      values.add(value);
    }
  }

  // RFC 9110 tchar. Build once per isolate so every set/add can check
  // the original code units without running a regular expression.
  static final Uint8List _tokenChars = _tokenTable();

  static Uint8List _tokenTable() {
    const chars =
        r"!#$%&'*+-.^_`|~0123456789"
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
    final table = Uint8List(128);
    for (final unit in chars.codeUnits) {
      table[unit] = 1;
    }
    return table;
  }

  static bool _isToken(String name) {
    if (name.isEmpty) {
      return false;
    }
    final chars = _tokenChars;
    for (var i = 0; i < name.length; i++) {
      final unit = name.codeUnitAt(i);
      if (unit >= chars.length || chars[unit] == 0) {
        return false;
      }
    }
    return true;
  }

  /// Whether [name] is a token with no upper-case letter: a name dart:io
  /// has lower-cased.
  static bool _isLowerToken(String name) {
    if (name.isEmpty) {
      return false;
    }
    final chars = _tokenChars;
    for (var i = 0; i < name.length; i++) {
      final unit = name.codeUnitAt(i);
      if (unit >= chars.length ||
          chars[unit] == 0 ||
          (unit >= 0x41 && unit <= 0x5A)) {
        return false;
      }
    }
    return true;
  }

  static String _checkName(String name) {
    if (_isLowerToken(name)) {
      return name;
    }
    if (!_isToken(name)) {
      throw ArgumentError.value(name, 'name', 'Invalid HTTP header name.');
    }
    return name.toLowerCase();
  }

  static String _checkValue(String name, String value) {
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      // One comparison for nearly every character.
      if (unit <= 0x0D && (unit == 0x0D || unit == 0x0A || unit == 0x00)) {
        throw ArgumentError.value(
          value,
          name,
          'HTTP header values must not contain CR, LF or NUL.',
        );
      }
    }
    return value;
  }

  /// Removes [name].
  void remove(String name) {
    if (_values.remove(name) == null && !_isLowerToken(name)) {
      _values.remove(name.toLowerCase());
    }
  }

  /// Lower-cased header names.
  Iterable<String> get names => _values.keys;

  /// All entries (lower-cased name → values).
  Iterable<MapEntry<String, List<String>>> get entries {
    if (_sharesLists) {
      _values.updateAll((_, values) => List.of(values));
      _sharesLists = false;
    }
    _handedOut = true;
    return _values.entries;
  }

  /// Calls [each] with every lower-cased name and its values, the list
  /// itself: only to be read.
  @internal
  void forEachList(void Function(String name, List<String> values) each) =>
      _values.forEach(each);

  /// Whether every name and value in here was checked by [set] or [add]:
  /// no list was handed out that could have been changed since.
  @internal
  bool get isChecked => !_handedOut && !_copiedAfterwards;

  /// Whether no header is set.
  bool get isEmpty => _values.isEmpty;

  /// The `content-type` header, if any.
  String? get contentType => first('content-type');

  /// A copy: a change to either leaves the other as it is.
  Headers copy() {
    if (_handedOut) {
      final result = Headers().._copiedAfterwards = true;
      _values.forEach((name, values) => result._values[name] = List.of(values));
      return result;
    }
    // The lists are shared until one of the two changes them.
    _sharesLists = true;
    return Headers._shared(_values).._copiedAfterwards = _copiedAfterwards;
  }

  /// Single-value projection (multiple values joined with `, `).
  Map<String, String> toSingleValueMap() => <String, String>{
    for (final entry in _values.entries) entry.key: entry.value.join(', '),
  };

  @override
  String toString() => _values.toString();

  /// The headers as a map for the logger, which redacts `authorization`,
  /// `cookie` and the other sensitive names before writing them.
  @override
  Object? toLogValue() => <String, Object?>{
    for (final MapEntry(:key, :value) in _values.entries)
      key: value.length == 1 ? value.single : List.of(value),
  };
}
