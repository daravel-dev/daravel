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

  /// What `package:daravel` sets by itself.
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
