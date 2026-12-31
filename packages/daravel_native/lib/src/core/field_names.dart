import 'dart:typed_data';

/// The name of a field as it goes out, `name: `, and the whole lines of it
/// with a value that is a constant of the framework.
final class FieldName {
  FieldName(this.bytes, [this._own = const []]);

  final Uint8List bytes;
  final List<(String, Uint8List)> _own;

  /// The line with [value], if that is one of those constants. Told by what
  /// it is, not by what it says: a value from anywhere else is checked and
  /// written, whatever it is.
  Uint8List? line(String value) {
    final own = _own;
    for (var i = 0; i < own.length; i++) {
      final (constant, line) = own[i];
      if (identical(constant, value)) return line;
    }
    return null;
  }
}

/// The names of answers' fields as they go out, `name: `, checked once.
///
/// The usual ones are there from the start and stay. Others are kept as
/// they come, up to [most] in all: an application that makes up names for
/// every answer fills the rest of the table, and pushes nothing out.
final class FieldNames {
  FieldNames() {
    for (final name in _usual) {
      _names[name] = FieldName(_line(name), [
        for (final value in _constants[name] ?? const <String>[])
          (value, _line(name, '$value\r\n')),
      ]);
    }
  }

  /// How many are kept, the usual ones among them.
  static const int most = 256;

  /// The longest that is kept.
  static const int longest = 64;

  static const List<String> _usual = [
    'accept-ranges',
    'access-control-allow-credentials',
    'access-control-allow-headers',
    'access-control-allow-methods',
    'access-control-allow-origin',
    'access-control-expose-headers',
    'access-control-max-age',
    'age',
    'allow',
    'cache-control',
    'connection',
    'content-disposition',
    'content-encoding',
    'content-language',
    'content-length',
    'content-range',
    'content-security-policy',
    'content-security-policy-report-only',
    'content-type',
    'cross-origin-embedder-policy',
    'cross-origin-opener-policy',
    'cross-origin-resource-policy',
    'date',
    'etag',
    'expires',
    'last-modified',
    'link',
    'location',
    'permissions-policy',
    'pragma',
    'referrer-policy',
    'retry-after',
    'server',
    'server-timing',
    'set-cookie',
    'strict-transport-security',
    'traceparent',
    'vary',
    'www-authenticate',
    'x-content-type-options',
    'x-frame-options',
    'x-powered-by',
    'x-ratelimit-limit',
    'x-ratelimit-remaining',
    'x-ratelimit-reset',
    'x-request-id',
    'x-robots-tag',
    'x-xss-protection',
  ];

  /// What `package:daravel` sets by itself. No field that the core writes:
  /// [FirstFields] takes these without asking.
  static const Map<String, List<String>> _constants = {
    'cache-control': ['no-store'],
    'content-type': [
      'application/json',
      'text/html; charset=utf-8',
      'text/plain; charset=utf-8',
    ],
    'referrer-policy': ['strict-origin-when-cross-origin'],
    'x-content-type-options': ['nosniff'],
    'x-frame-options': ['DENY'],
  };

  final Map<String, FieldName> _names = {};

  int get length => _names.length;

  /// [name], if it is kept.
  FieldName? operator [](String name) => _names[name];

  /// Keeps [name], which was checked, while there is room for it.
  void keep(String name) {
    if (_names.length < most && name.length <= longest) {
      _names[name] = FieldName(_line(name));
    }
  }

  static Uint8List _line(String name, [String rest = '']) =>
      Uint8List.fromList('$name: $rest'.codeUnits);
}

/// The lines that answers begin with, together: most begin with the same
/// constants of the framework ([FieldName.line]), which then are one copy, and
/// no name is looked up.
final class FirstFields {
  FirstFields(this._names);

  final FieldNames _names;

  /// How many lines are kept.
  static const int most = 16;

  final List<String> _fields = List.filled(most, '');
  final List<String> _values = List.filled(most, '');
  final Int32List _ends = Int32List(most + 1);
  int _kept = 0;

  /// The lines of this answer are the first [length] of these.
  Uint8List get bytes => _bytes;
  Uint8List _bytes = Uint8List(256);
  int get length => _ends[_at];

  /// How many fields of this answer are among them.
  int _at = 0;

  /// Another answer.
  void begin() => _at = 0;

  /// Takes the next field, unless its line is no constant. Those behind one
  /// that was not taken are not for this.
  bool takes(String name, String value) {
    final at = _at;
    if (at < _kept &&
        identical(_fields[at], name) &&
        identical(_values[at], value)) {
      _at = at + 1;
      return true;
    }
    return _learns(at, name, value);
  }

  bool _learns(int at, String name, String value) {
    if (at == most) return false;
    final line = _names[name]?.line(value);
    if (line == null) return false;
    final start = _ends[at];
    final end = start + line.length;
    if (end > _bytes.length) {
      _bytes = Uint8List(2 * end)..setRange(0, start, _bytes);
    }
    _bytes.setRange(start, end, line);
    _fields[at] = name;
    _values[at] = value;
    _ends[at + 1] = end;
    _kept = _at = at + 1;
    return true;
  }
}
