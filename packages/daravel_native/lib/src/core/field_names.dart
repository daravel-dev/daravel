import 'dart:typed_data';

/// The names of answers' fields as they go out, `name: `, checked once.
///
/// The usual ones are there from the start and stay. Others are kept as
/// they come, up to [most] in all: an application that makes up names for
/// every answer fills the rest of the table, and pushes nothing out.
final class FieldNames {
  FieldNames() {
    for (final name in _usual) {
      _lines[name] = _line(name);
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

  final Map<String, Uint8List> _lines = {};

  int get length => _lines.length;

  /// The bytes of [name], if they are kept.
  Uint8List? operator [](String name) => _lines[name];

  /// Keeps [name], which was checked, while there is room for it.
  void keep(String name) {
    if (_lines.length < most && name.length <= longest) {
      _lines[name] = _line(name);
    }
  }

  static Uint8List _line(String name) =>
      Uint8List.fromList([...name.codeUnits, 0x3A, 0x20]);
}
