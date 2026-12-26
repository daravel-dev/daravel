import 'dart:convert';

import '../foundation/clock.dart';
import '../foundation/hmac_keys.dart';

import 'package:crypto/crypto.dart';

/// Signs and verifies URLs with HMAC-SHA256 (Laravel `URL::signedRoute`).
///
/// The signature covers the path and query string (not the scheme/host), so
/// links stay valid behind reverse proxies that rewrite the host; this is
/// what Laravel signs for a relative URL (`absolute: false`, verified by
/// the `signed:relative` middleware), while its default signs the absolute
/// URL. A URL of a route with a domain also covers its host, which Laravel
/// signs differently: as `//host/path`. A path that itself begins with `//`
/// is therefore neither signed nor verified without a host, so the signed
/// text names one route. No relative URL of Laravel's begins that way.
///
/// [UrlSigner.fromAppKey] keys the HMAC as Laravel does, with `APP_KEY` as
/// written (`base64:` prefix included), and verifies with the previous
/// keys it is given as well (the application gives it `APP_PREVIOUS_KEYS`),
/// so, unless `SIGNED_URL_DECODED_KEY` is set, a Laravel application with
/// the same keys accepts the relative URLs signed here and the other way
/// round.
final class UrlSigner {
  /// A signer that signs with [key] and verifies with [key] and then with
  /// each of [previousKeys], the keys of before a rotation. An empty or
  /// all-zero key verifies nothing.
  UrlSigner(
    List<int> key, {
    Iterable<List<int>> previousKeys = const <List<int>>[],
  }) : this._(key, <List<int>>[key, ...previousKeys]);

  /// Every path comes here: an empty or all-zero key never verifies. HMAC
  /// pads a key with zero bytes up to its block, so an all-zero key is the
  /// empty key, which anybody has.
  UrlSigner._(List<int> signingKey, List<List<int>> verifyingKeys)
    : _hmac = Hmac(sha256, signingKey),
      _verifiers = <Hmac>[
        for (final key in _distinct(verifyingKeys))
          if (hmacEffectiveLength(key) > 0) Hmac(sha256, key),
      ];

  /// Builds a signer from an `APP_KEY` value (`base64:...` or raw text) and
  /// the keys of `APP_PREVIOUS_KEYS` (Laravel's `app.previous_keys`).
  ///
  /// A previous key counts only when it is a key AES-256 takes: `base64:`
  /// followed by base64 of exactly 32 bytes, as `APP_KEY` must be, or,
  /// without the prefix, exactly 32 bytes as written, as Laravel's
  /// encrypter accepts; and when those 32 bytes are not mostly zero bytes:
  /// at least 16 must remain once the trailing zero bytes are removed, as
  /// HMAC pads a key with zeros (a random key falls short with odds of
  /// 2^-136). Any other previous key (`base64:`, `base64:AA==`, a short
  /// text, an all-zero placeholder) is skipped in both forms, because a key
  /// of another length was never accepted as `APP_KEY` and a mostly-zero
  /// one is close to the empty key, and [onSkippedPreviousKey] is called
  /// with its position in [previousKeys], counted from 1. Blank entries are
  /// skipped silently. [appKey] itself is not checked here (the application
  /// refuses to boot with an `APP_KEY` that is not `base64:` and 32 bytes),
  /// except that an all-zero [appKey] verifies in neither form, so such a
  /// signer refuses even the URLs it signs.
  ///
  /// New URLs are signed with [appKey] as written, as Laravel signs them.
  /// Every key verifies both as written and in the form Daravel 1.28 and
  /// earlier signed with, the bytes a `base64:` key decodes to, so URLs
  /// signed before the upgrade keep working. [signWithDecodedKey] signs new
  /// URLs in that older form, for as long as an instance of 1.28 or earlier
  /// must accept them (a rolling deploy, a possible rollback); Laravel does
  /// not accept them then. Accepting the decoded form is what keeps URLs
  /// signed by 1.28 and earlier working; as a change in what verifies, it
  /// would be removed only in a minor release, with a breaking upgrade
  /// note, never in a patch.
  ///
  /// A malformed `base64:` [appKey] throws a [FormatException].
  factory UrlSigner.fromAppKey(
    String appKey, {
    Iterable<String> previousKeys = const <String>[],
    bool signWithDecodedKey = false,
    void Function(int position)? onSkippedPreviousKey,
  }) {
    final written = utf8.encode(appKey);
    final decoded = _decode(appKey);
    final verifying = <List<int>>[
      // The text of an all-zero key is a placeholder anybody can copy.
      if (hmacEffectiveLength(decoded) > 0) ...[written, decoded],
    ];
    var position = 0;
    for (final key in previousKeys) {
      position++;
      if (key.trim().isEmpty) {
        continue;
      }
      final bytes = _keyBytes(key);
      if (bytes == null) {
        onSkippedPreviousKey?.call(position);
        continue;
      }
      verifying
        ..add(utf8.encode(key))
        ..add(bytes);
    }
    return UrlSigner._(signWithDecodedKey ? decoded : written, verifying);
  }

  /// The query parameter of the signature.
  static const String signatureParam = 'signature';

  /// The query parameter of the expiry time.
  static const String expiresParam = 'expires';

  final Hmac _hmac;

  /// The keys a signature is checked against, the current key's first.
  final List<Hmac> _verifiers;

  /// The bytes Daravel 1.28 and earlier keyed the HMAC with.
  static List<int> _decode(String appKey) {
    const prefix = 'base64:';
    return appKey.startsWith(prefix)
        ? base64.decode(appKey.substring(prefix.length))
        : utf8.encode(appKey);
  }

  /// The 32 bytes AES-256 would use of [key] (decoded from `base64:`, or
  /// as written), or `null` when it has no such bytes or they are mostly
  /// zero bytes.
  static List<int>? _keyBytes(String key) {
    final List<int> bytes;
    try {
      bytes = _decode(key);
    } on FormatException {
      return null;
    }
    return bytes.length == 32 &&
            hmacEffectiveLength(bytes) >= minHmacEffectiveLength
        ? bytes
        : null;
  }

  static List<List<int>> _distinct(List<List<int>> keys) {
    final kept = <List<int>>[];
    for (final key in keys) {
      if (!kept.any((k) => _sameBytes(k, key))) {
        kept.add(key);
      }
    }
    return kept;
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  /// Appends `expires` (optional) and `signature` to [pathAndQuery]. With
  /// [host], the route's host is part of what is signed: a URL signed for
  /// one tenant must not work on another's. The scheme is not, because a
  /// proxy may end TLS in front of the application.
  ///
  /// Throws an [ArgumentError] for a path that begins with `//` without a
  /// [host], and with one for a [host] that holds a `/` or a path that does
  /// not begin with one: [verify] accepts none of them. A `#fragment`, which
  /// a client does not send, is refused too: add it to the signed URL.
  String sign(String pathAndQuery, {DateTime? expires, String? host}) {
    if (pathAndQuery.contains('#')) {
      throw ArgumentError(
        'A fragment is no part of what is signed: add it to the signed URL',
        'pathAndQuery',
      );
    }
    if (_bound(pathAndQuery, host) == null) {
      throw host == null
          ? ArgumentError(
              'A path to sign begins with one slash, not two',
              'pathAndQuery',
            )
          : ArgumentError(
              'For a host, a path to sign begins with a slash, and the host '
              'holds none',
            );
    }
    var base = pathAndQuery;
    if (expires != null) {
      base = _append(
        base,
        expiresParam,
        '${expires.toUtc().millisecondsSinceEpoch ~/ 1000}',
      );
    }
    return _append(base, signatureParam, _signature(_bound(base, host)!));
  }

  /// Whether [uri] carries a valid, unexpired signature made with one of
  /// the keys.
  bool verify(Uri uri, {DateTime? now, String? host}) {
    final Map<String, String> query;
    try {
      query = uri.queryParameters;
    } on FormatException {
      return false; // Bytes that are not UTF-8: nothing to compare.
    } on ArgumentError {
      return false; // A malformed percent-encoding.
    }
    final signature = query[signatureParam];
    if (signature == null || signature.isEmpty) {
      return false;
    }
    final expires = query[expiresParam];
    if (expires != null) {
      final seconds = int.tryParse(expires);
      if (seconds == null) {
        return false;
      }
      final current =
          (now ?? Clock.now()).toUtc().millisecondsSinceEpoch ~/ 1000;
      if (current > seconds) {
        return false;
      }
    }
    final bound = _bound(_stripSignature(uri), host);
    if (bound == null) {
      return false;
    }
    // Laravel leaves a `|` in the path it signs, and [Uri] escapes it.
    final question = bound.indexOf('?');
    final path = question < 0 ? bound : bound.substring(0, question);
    final signed = [
      bound,
      if (path.contains('%7C'))
        path.replaceAll('%7C', '|') + bound.substring(path.length),
    ];
    for (final data in signed.map(utf8.encode)) {
      for (final hmac in _verifiers) {
        if (_constantTimeEquals(hmac.convert(data).toString(), signature)) {
          return true;
        }
      }
    }
    return false;
  }

  /// The text that is signed for [data], a path and query: [data] itself,
  /// or `//host/path` for a route with a domain. `null` for what would read
  /// as the other of the two: the first `/` after `//` ends the host, and
  /// nothing but a host follows `//`.
  static String? _bound(String data, String? host) {
    if (host == null) {
      return data.startsWith('//') ? null : data;
    }
    return host.contains('/') || !data.startsWith('/')
        ? null
        : '//${host.toLowerCase()}$data';
  }

  String _signature(String data) => _hmac.convert(utf8.encode(data)).toString();

  static String _append(String base, String key, String value) {
    final separator = base.contains('?') ? '&' : '?';
    return '$base$separator${Uri.encodeQueryComponent(key)}=${Uri.encodeQueryComponent(value)}';
  }

  /// Rebuilds `path?query` from [uri] without the signature parameter,
  /// preserving the original parameter order.
  static String _stripSignature(Uri uri) {
    if (uri.query.isEmpty) {
      return uri.path;
    }
    final kept = uri.query
        .split('&')
        .where(
          (pair) => pair.isNotEmpty && !pair.startsWith('$signatureParam='),
        )
        .join('&');
    return kept.isEmpty ? uri.path : '${uri.path}?$kept';
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) {
      return false;
    }
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
