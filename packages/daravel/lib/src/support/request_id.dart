import '../foundation/env.dart';
import '../foundation/secure_random.dart';

/// Generates opaque, URL-safe request identifiers, and checks the ones a
/// trusted proxy sends (`REQUEST_ID_TRUST_HEADER`).
final class RequestId {
  const RequestId._();

  /// 24 hex characters (96 bits), as unpredictable as those of
  /// `Random.secure()`: from [IdRandom], which asks the system once for
  /// many requests, not three times for each.
  static String generate() => IdRandom.instance.hex(3);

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
