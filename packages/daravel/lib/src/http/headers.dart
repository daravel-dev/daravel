import 'dart:io';
import 'dart:typed_data';

import '../foundation/loggable.dart';

/// Case-insensitive, multi-value HTTP header collection.
final class Headers implements Loggable {
  /// Creates headers from a map whose values are `String` or `List<String>`.
  Headers([Map<String, Object>? initial]) {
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
  factory Headers.fromHttpHeaders(HttpHeaders headers) {
    final result = Headers();
    headers.forEach((name, values) {
      for (final value in values) {
        result.add(name, value);
      }
    });
    return result;
  }

  final Map<String, List<String>> _values = <String, List<String>>{};

  /// First value of [name], or `null`.
  String? operator [](String name) => first(name);

  /// First value of [name], or `null`.
  String? first(String name) {
    final values = _values[name.toLowerCase()];
    return values == null || values.isEmpty ? null : values.first;
  }

  /// All values of [name] (empty when absent).
  List<String> all(String name) =>
      List.unmodifiable(_values[name.toLowerCase()] ?? const <String>[]);

  /// Whether [name] is present.
  bool has(String name) => _values.containsKey(name.toLowerCase());

  /// Replaces all values of [name] with [value].
  ///
  /// Throws [ArgumentError] for header injection attempts: names that are
  /// not RFC 9110 tokens and values containing CR, LF or NUL.
  void set(String name, String value) =>
      _values[_checkName(name)] = <String>[_checkValue(name, value)];

  /// Appends [value] to [name] (validated like [set]).
  void add(String name, String value) => _values
      .putIfAbsent(_checkName(name), () => <String>[])
      .add(_checkValue(name, value));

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

  static String _checkName(String name) {
    if (!_isToken(name)) {
      throw ArgumentError.value(name, 'name', 'Invalid HTTP header name.');
    }
    return name.toLowerCase();
  }

  static String _checkValue(String name, String value) {
    for (final unit in value.codeUnits) {
      if (unit == 0x0D || unit == 0x0A || unit == 0x00) {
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
  void remove(String name) => _values.remove(name.toLowerCase());

  /// Lower-cased header names.
  Iterable<String> get names => _values.keys;

  /// All entries (lower-cased name → values).
  Iterable<MapEntry<String, List<String>>> get entries => _values.entries;

  /// Whether no header is set.
  bool get isEmpty => _values.isEmpty;

  /// The `content-type` header, if any.
  String? get contentType => first('content-type');

  /// Deep copy.
  Headers copy() {
    final result = Headers();
    _values.forEach((name, values) => result._values[name] = List.of(values));
    return result;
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
      key: value.length == 1 ? value.single : value,
  };
}
