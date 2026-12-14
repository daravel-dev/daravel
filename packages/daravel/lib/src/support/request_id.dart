import 'dart:math';

import '../foundation/env.dart';

/// Generates opaque, URL-safe request identifiers, and checks the ones a
/// trusted proxy sends (`REQUEST_ID_TRUST_HEADER`).
final class RequestId {
  const RequestId._();

  static final Random _random = Random.secure();

  /// 24 hex characters (96 bits of entropy), drawn as three 32-bit values:
  /// each `Random.secure()` call reads from the OS, so fewer calls matter on
  /// a per-request path.
  static String generate() => _word() + _word() + _word();

  static String _word() =>
      _random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0');

  static final RegExp _valid = RegExp(r'^[A-Za-z0-9._-]{8,128}$');

  /// Whether [value] may be a request id taken from a trusted proxy: 8 to
  /// 128 ASCII letters, digits, `.`, `_` or `-`. nginx's `$request_id`, a
  /// UUID and a ULID are; a value with a space, a comma (a list), a
  /// control character or any other character is not.
  static bool isValid(String value) => _valid.hasMatch(value);

  /// The header a trusted proxy's request id is read from, lower-cased:
  /// `REQUEST_ID_TRUST_HEADER` (`X-Request-Id`, say). `null`, the
  /// default, when it is unset or empty: no header is read. A value that
  /// is not a header name is an error at boot.
  static String? trustHeaderFromEnv(Env env) {
    final name = env.maybeString('REQUEST_ID_TRUST_HEADER')?.trim() ?? '';
    if (name.isEmpty) {
      return null;
    }
    if (!_headerName.hasMatch(name)) {
      throw ArgumentError.value(
        name,
        'REQUEST_ID_TRUST_HEADER',
        'must be a header name, such as X-Request-Id',
      );
    }
    return name.toLowerCase();
  }

  /// An RFC 9110 token.
  static final RegExp _headerName = RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$");
}
