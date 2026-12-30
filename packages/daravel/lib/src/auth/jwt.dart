import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../foundation/cancellation.dart';
import '../foundation/clock.dart';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart' as cg;

import '../foundation/exceptions.dart';
import '../foundation/hmac_keys.dart';
import '../foundation/hmac_sha256.dart';
import '../foundation/untrusted_json.dart';
import '../http/request.dart';
import 'contracts.dart';
import 'ed25519_key_pairs.dart';
import 'es256.dart';
import 'p256_encoding.dart';
import 'rs256.dart';
import 'hashing.dart' show constantTimeBytesEquals;
import 'tokens.dart' show bearerTokenOf;

/// Signing algorithms (BLUEPRINT_V2 §7.6.2): HMAC-SHA256, Ed25519 and
/// ECDSA P-256 with SHA-256, and RS256 to verify tokens of identity
/// providers.
enum JwtAlgorithm {
  /// HMAC with SHA-256, with a shared secret.
  hs256('HS256'),

  /// Ed25519 signatures, with a key pair.
  eddsa('EdDSA'),

  /// ECDSA P-256 with SHA-256 (RFC 7518, section 3.4), with a key pair:
  /// what tymon/jwt-auth and firebase/php-jwt call ES256.
  es256('ES256'),

  /// RSASSA-PKCS1-v1_5 with SHA-256 (RFC 7518 §3.3), verification only:
  /// the tokens of Google, Firebase, Auth0, Keycloak and other identity
  /// providers, checked with the keys they publish ([RsaJwtKey],
  /// [JsonWebKeySet], `JwksVerifier`).
  rs256('RS256');

  /// The algorithm written as [header] in the JWT header.
  const JwtAlgorithm(this.header);

  /// Value of the `alg` header.
  final String header;

  /// The algorithm a setting names (`HS256`, `EdDSA`, `ES256`, `RS256`), in
  /// lower case too. The `alg` of a token must be [header] exactly.
  static JwtAlgorithm parse(String value) => values.firstWhere(
    (a) => a.header == value || a.name == value.toLowerCase(),
    orElse: () => throw ConfigException(
      'Unsupported JWT algorithm [$value]; use HS256, EdDSA or ES256, '
      'or RS256 to verify only.',
    ),
  );
}

/// A signing/verification key with an optional `kid` for rotation.
sealed class JwtKey {
  /// A key, identified by [kid] in the JWT header.
  const JwtKey({this.kid});

  /// The key id, when there are several keys.
  final String? kid;

  /// The algorithm this key signs with.
  JwtAlgorithm get algorithm;
}

/// Shared secret for HS256. An empty secret is refused: HMAC over an
/// empty key signs and verifies like any other, so a `JWT_SECRET` that
/// was never set would accept tokens anyone could mint. So is a secret of
/// zero bytes only (32 of them, the placeholder `base64:AAAA...A=`): HMAC
/// pads a key with zero bytes up to its block size, so such a secret is
/// the empty key. `AuthManager` also requires 32 bytes for the guard's
/// secret, at least 16 of them left once its trailing zero bytes are
/// removed; this is the floor for every other use of the codec.
final class HmacJwtKey extends JwtKey {
  /// An HS256 key from [secret]; throws [ArgumentError] when [secret] is
  /// empty or all zero bytes.
  HmacJwtKey(List<int> secret, {super.kid})
    : secret = Uint8List.fromList(secret) {
    if (secret.isEmpty) {
      throw ArgumentError.value(
        secret,
        'secret',
        'an HMAC key must not be empty',
      );
    }
    if (hmacEffectiveLength(secret) == 0) {
      throw ArgumentError(
        'an HMAC key must not be all zero bytes: HMAC pads a key with zero '
            'bytes, so this one is the empty key',
        'secret',
      );
    }
  }

  /// Uses the UTF-8 bytes of [secret].
  factory HmacJwtKey.fromString(String secret, {String? kid}) =>
      HmacJwtKey(utf8.encode(secret), kid: kid);

  /// The shared secret.
  final Uint8List secret;

  HmacSha256? _made;

  /// The HMAC under [secret], made once for as long as it holds the same
  /// bytes.
  HmacSha256 get _mac {
    final made = _made;
    return made != null && made.isFor(secret)
        ? made
        : _made = HmacSha256(secret);
  }

  @override
  JwtAlgorithm get algorithm => JwtAlgorithm.hs256;
}

/// Ed25519 key for EdDSA. Verification only needs [publicKey]; signing also
/// needs the 32-byte [seed]. Where the Dart implementation signs, the key
/// pair is derived from the seed at the key's first signature and used
/// again by the later ones, for as long as the seed holds the same bytes.
final class Ed25519JwtKey extends JwtKey {
  /// An EdDSA key: [publicKey] verifies; [seed] (the private key) signs.
  const Ed25519JwtKey({required this.publicKey, this.seed, super.kid});

  /// The public key.
  final List<int> publicKey;

  /// The private key seed; null for a key that only verifies.
  final List<int>? seed;

  /// Whether this key can sign.
  bool get canSign => seed != null;

  @override
  JwtAlgorithm get algorithm => JwtAlgorithm.eddsa;

  /// Generates a fresh key pair: `JWT_PUBLIC_KEY` is the base64 of its
  /// [publicKey], `JWT_PRIVATE_KEY` that of its [seed].
  static Future<Ed25519JwtKey> generate({String? kid}) async {
    final random = Random.secure();
    final seed = List<int>.generate(32, (_) => random.nextInt(256));
    final pair = await cg.Ed25519().newKeyPairFromSeed(seed);
    final public = await pair.extractPublicKey();
    return Ed25519JwtKey(publicKey: public.bytes, seed: seed, kid: kid);
  }
}

/// ECDSA P-256 key for ES256, as tymon/jwt-auth and firebase/php-jwt use
/// it. Verification only needs [publicKey]; signing also needs
/// [privateKey].
///
/// Signatures are the 64 bytes `r || s` of RFC 7518, section 3.4. On
/// Linux the system's `libcrypto` signs and verifies (`NativeEcdsaP256`),
/// elsewhere a Dart implementation. `libcrypto` signs with a random nonce
/// and the Dart implementation with RFC 6979's, so the same claims give
/// different tokens from one signature to the next; every one of them
/// verifies, here and in PHP.
final class Es256JwtKey extends JwtKey {
  /// An ES256 key from [publicKey], the uncompressed point (65 bytes, `04
  /// || x || y`), and [privateKey], the 32-byte scalar. Throws
  /// [ArgumentError] when the point is not on P-256, the scalar is not
  /// from 1 to n - 1, or the scalar is not that of the point.
  factory Es256JwtKey({
    required List<int> publicKey,
    List<int>? privateKey,
    String? kid,
  }) {
    if (!p256IsPublicKey(publicKey)) {
      throw ArgumentError.value(
        '${publicKey.length} bytes',
        'publicKey',
        'not an uncompressed point of P-256',
      );
    }
    if (privateKey != null) {
      if (!p256IsPrivateKey(privateKey)) {
        throw ArgumentError.value(
          '${privateKey.length} bytes',
          'privateKey',
          'not a P-256 private key',
        );
      }
      if (!_samePoint(es256PublicKeyOf(privateKey), publicKey)) {
        throw ArgumentError(
          'the private key is not that of the public key',
          'privateKey',
        );
      }
    }
    return Es256JwtKey._(
      Uint8List.fromList(publicKey),
      privateKey == null ? null : Uint8List.fromList(privateKey),
      kid,
    );
  }

  Es256JwtKey._(this._publicKey, this._privateKey, String? kid)
    : super(kid: kid);

  /// A key from PEM, as `openssl` writes it and tymon/jwt-auth reads it
  /// (`JWT_PUBLIC_KEY`, `JWT_PRIVATE_KEY`): [privateKey] in SEC 1 (`BEGIN
  /// EC PRIVATE KEY`) or PKCS#8 (`BEGIN PRIVATE KEY`), [publicKey] a
  /// SubjectPublicKeyInfo (`BEGIN PUBLIC KEY`). Either may be left out:
  /// the public key is derived from the private one when not given, and a
  /// key without [privateKey] only verifies. A literal `\n` counts as a
  /// line break, for a key kept on one line of `.env`. An encrypted key,
  /// another curve or a malformed key is a [FormatException].
  factory Es256JwtKey.fromPem({
    String? privateKey,
    String? publicKey,
    String? kid,
  }) {
    Uint8List? scalar;
    Uint8List? point;
    if (privateKey != null) {
      final pem = p256Pem(privateKey, const {'EC PRIVATE KEY', 'PRIVATE KEY'});
      final key = p256PrivateKeyFromDer(pem.der);
      scalar = key.privateKey;
      point = key.publicKey;
    }
    if (publicKey != null) {
      final given = p256PublicKeyFromSpki(
        p256Pem(publicKey, const {'PUBLIC KEY'}).der,
      );
      point = given;
    }
    if (scalar == null && point == null) {
      throw ArgumentError('give privateKey, publicKey or both');
    }
    try {
      return Es256JwtKey(
        publicKey: point ?? es256PublicKeyOf(scalar!),
        privateKey: scalar,
        kid: kid,
      );
    } on ArgumentError catch (error) {
      throw FormatException('${error.message}.');
    }
  }

  /// A key from a JWK of `kty` `EC` and `crv` `P-256` (RFC 7518, section
  /// 6.2): `x` and `y`, and `d` to sign. [kid] defaults to the JWK's own.
  /// Anything else is a [FormatException].
  factory Es256JwtKey.fromJwk(Map<String, Object?> jwk, {String? kid}) {
    if (jwk['kty'] != 'EC' || jwk['crv'] != 'P-256') {
      throw const FormatException('Not an EC P-256 JWK.');
    }
    Uint8List coordinate(String name) {
      final value = jwk[name];
      if (value is! String) {
        throw FormatException('The JWK has no "$name".');
      }
      final Uint8List bytes;
      try {
        bytes = base64Url.decode(
          value.padRight((value.length + 3) ~/ 4 * 4, '='),
        );
      } on FormatException {
        // A fresh exception: the decoder's quotes the input, which for
        // "d" is the private key.
        throw FormatException('The JWK\'s "$name" is not base64url.');
      }
      if (bytes.length != 32) {
        throw FormatException('The JWK\'s "$name" is not 32 bytes.');
      }
      return bytes;
    }

    try {
      return Es256JwtKey(
        publicKey: [0x04, ...coordinate('x'), ...coordinate('y')],
        privateKey: jwk.containsKey('d') ? coordinate('d') : null,
        kid: kid ?? (jwk['kid'] is String ? jwk['kid']! as String : null),
      );
    } on ArgumentError catch (error) {
      throw FormatException('${error.message}.');
    }
  }

  final Uint8List _publicKey;
  final Uint8List? _privateKey;

  /// The uncompressed public point (65 bytes); a copy.
  Uint8List get publicKey => Uint8List.fromList(_publicKey);

  /// Whether this key can sign.
  bool get canSign => _privateKey != null;

  @override
  JwtAlgorithm get algorithm => JwtAlgorithm.es256;

  static bool _samePoint(List<int> a, List<int> b) {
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
}

/// RSA public key for RS256 (RFC 7518 §3.3). It only verifies: Daravel
/// signs its own tokens with HS256, EdDSA or ES256, and RS256 keys are
/// those an identity provider publishes, usually read from its JSON Web
/// Key Set ([RsaJwtKey.fromJwk], [JsonWebKeySet]).
final class RsaJwtKey extends JwtKey {
  /// A key from its [modulus] (`n`) and public [exponent] (`e`); any other
  /// than these is an [ArgumentError]:
  ///
  /// - a modulus of 2048 bits (the least RFC 7518 §3.3 allows) to 8192,
  ///   and odd, as every product of two large primes is;
  /// - an odd exponent from 65537 (FIPS 186-5 allows none under it) to
  ///   under 2^32. The upper bounds keep the cost of a verification, which
  ///   grows with both, to a few milliseconds.
  RsaJwtKey({required this.modulus, required this.exponent, super.kid}) {
    if (modulus.isNegative ||
        modulus.bitLength < 2048 ||
        modulus.bitLength > _maxBits) {
      throw ArgumentError.value(
        modulus.bitLength,
        'modulus',
        'an RS256 key must be 2048 (RFC 7518 §3.3) to $_maxBits bits',
      );
    }
    if (modulus.isEven) {
      throw ArgumentError('an RSA modulus is odd', 'modulus');
    }
    if (exponent < _minExponent || exponent.bitLength > 32 || exponent.isEven) {
      throw ArgumentError(
        'an RSA public exponent must be odd, at least 65537 and under 2^32',
        'exponent',
      );
    }
  }

  static const int _maxBits = 8192;
  static final BigInt _minExponent = BigInt.from(65537);

  /// A key from an RSA JWK (RFC 7518 §6.3: `kty` `RSA`, base64url `n` and
  /// `e`, optional `kid`). Throws [FormatException] for anything else and
  /// [ArgumentError] for a key [RsaJwtKey.new] refuses.
  factory RsaJwtKey.fromJwk(Map<String, Object?> jwk) {
    final n = jwk['n'];
    final e = jwk['e'];
    final kid = jwk['kid'];
    if (jwk['kty'] != 'RSA' || n is! String || e is! String) {
      throw const FormatException('Not an RSA JSON Web Key.');
    }
    if (kid != null && kid is! String) {
      throw const FormatException('The JWK kid is not a string.');
    }
    final modulus = JwtCodec._decode(n);
    final exponent = JwtCodec._decode(e);
    // Before the numbers are built, whose cost is quadratic; one zero byte
    // in front is a sign byte some providers leave there.
    if (modulus.length > _maxBits ~/ 8 + 1 || exponent.length > 5) {
      throw const FormatException('The RSA JSON Web Key is too large.');
    }
    return RsaJwtKey(
      modulus: rsaInteger(modulus),
      exponent: rsaInteger(exponent),
      kid: kid as String?,
    );
  }

  /// The modulus `n`.
  final BigInt modulus;

  /// The public exponent `e`.
  final BigInt exponent;

  /// The length of the modulus and of every signature, in bytes.
  int get length => (modulus.bitLength + 7) ~/ 8;

  @override
  JwtAlgorithm get algorithm => JwtAlgorithm.rs256;
}

/// Raised for malformed, expired, not-yet-valid or badly signed tokens.
final class JwtException extends DaravelException {
  /// A token that is malformed, expired, or wrongly signed.
  const JwtException(super.message);
}

/// The keys of the identity provider could not be loaded, so nothing is
/// known about the token (`JwksVerifier.verify`): a temporary failure of the
/// service, which a caller may answer with `503`, and not a refusal of the
/// credentials. Code that catches [JwtException] refuses the token.
///
/// `JwtGuard` never sees it: it verifies its own tokens, with its own keys.
final class JwtKeysUnavailableException extends JwtException {
  /// The keys could not be loaded.
  const JwtKeysUnavailableException(super.message);
}

/// Verified claims of a token.
final class JwtClaims {
  /// The [claims] and [header] of a token.
  const JwtClaims(this.claims, {this.header = const <String, Object?>{}})
    : _signed = null;

  /// Those of a verified token, whose header and claims are [_signed].
  const JwtClaims._(this.claims, this.header, this._signed);

  final String? _signed;

  /// What a denylist knows the token by: its [jti], else, when its issuer
  /// writes none, the SHA-256 of what is signed. The signature is left out:
  /// the same token may have several. Null for claims without a token.
  String? get _revocationId {
    if (jti case final id? when id.isNotEmpty) {
      return id;
    }
    final signed = _signed;
    return signed == null
        ? null
        : 'sha256:${base64Url.encode(crypto.sha256.convert(utf8.encode(signed)).bytes).replaceAll('=', '')}';
  }

  /// The payload claims.
  final Map<String, Object?> claims;

  /// The header.
  final Map<String, Object?> header;

  /// The claim [name].
  Object? operator [](String name) => claims[name];

  /// The `sub` claim: the user's id. An integer is given as its digits,
  /// since tymon/jwt-auth 1.x and applications on firebase/php-jwt write the
  /// id of the user as it is; null for anything else that is no string. That
  /// includes an integer past 64 bits, which JSON decoding rounds, so that
  /// two users could have one subject. A verifier whose required claims
  /// name `sub` ([JwtCodec.requiredClaims]) refuses a token without a
  /// subject.
  String? get subject => _subjectOf(claims['sub']);

  static String? _subjectOf(Object? sub) => switch (sub) {
    final String value => value,
    final int value => '$value',
    _ => null,
  };

  /// The `iss` claim; null when it is not a string. The getters never
  /// throw: a token's claims come from outside.
  String? get issuer => _string(claims['iss']);

  /// The `aud` claim: a string or a list.
  Object? get audience => claims['aud'];

  /// The `jti` claim: the token's id; null when it is not a string.
  String? get jti => _string(claims['jti']);

  /// The `exp` claim as a time.
  DateTime? get expiresAt => _time(claims['exp']);

  /// The `nbf` claim as a time.
  DateTime? get notBefore => _time(claims['nbf']);

  /// The `iat` claim as a time.
  DateTime? get issuedAt => _time(claims['iat']);

  /// The key id of the header; null when it is not a string.
  String? get kid => _string(header['kid']);

  static String? _string(Object? value) => value is String ? value : null;

  /// The latest instant a [DateTime] holds, in milliseconds.
  static const int _maxMs = 8640000000000000;

  /// A NumericDate claim as a time; null when it is not a number or no
  /// [DateTime] can hold it (`1e308`).
  static DateTime? _time(Object? value) {
    // The range first, in seconds: multiplied before, a large int wrapped
    // around (2^62 * 1000 is 0 in 64 bits) and read as 1970. Compared
    // both ways, not with abs(): -2^63.abs() is still negative.
    if (value is! num ||
        !value.isFinite ||
        value > _maxSeconds ||
        value < -_maxSeconds) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(
      (value * 1000).round(),
      isUtc: true,
    );
  }

  /// [_maxMs] in seconds.
  static const int _maxSeconds = _maxMs ~/ 1000;
}

/// Signs and verifies JWTs (RFC 7519) with a key ring.
///
/// The first key signs; verification picks the key by `kid` when present,
/// otherwise tries every key of the token's algorithm — which is what makes
/// rotation painless: add the new key first, keep the old one for a while.
/// The keys of before a rotation can go in [previousKeys] instead, which
/// verify whatever `kid` a token carries.
final class JwtCodec {
  /// A codec signing with the first of [keys] and verifying with the one
  /// the header names, or with one of [previousKeys].
  JwtCodec({
    required List<JwtKey> keys,
    List<JwtKey> previousKeys = const <JwtKey>[],
    this.leeway = const Duration(seconds: 30),
    this.issuer,
    this.audience,
    List<String> requiredClaims = const <String>[],
    DateTime Function()? clock,
  }) : keys = List<JwtKey>.unmodifiable(keys),
       previousKeys = List<JwtKey>.unmodifiable(previousKeys),
       requiredClaims = List<String>.unmodifiable(requiredClaims),
       _clock = clock ?? _utcNow {
    if (keys.isEmpty) {
      throw const ConfigException('JwtCodec needs at least one key.');
    }
  }

  /// HS256 with one secret (`JWT_SECRET`).
  factory JwtCodec.hs256(
    String secret, {
    Duration leeway = const Duration(seconds: 30),
    String? issuer,
    String? audience,
    List<String> requiredClaims = const <String>[],
  }) => JwtCodec(
    keys: <JwtKey>[HmacJwtKey.fromString(secret)],
    leeway: leeway,
    issuer: issuer,
    audience: audience,
    requiredClaims: requiredClaims,
  );

  /// The keys, the signing one first.
  final List<JwtKey> keys;

  /// Keys that verify and never sign: the keys of before a rotation
  /// (`JWT_PREVIOUS_SECRETS` for the guards of `AuthManager.jwt`), tried
  /// after [keys]. A previous key without a
  /// `kid` is tried for a token of its algorithm whatever `kid` the token
  /// carries, since what the tokens it signed carry is not known: a
  /// `JWT_KID` that was renamed, removed or kept across the rotation.
  /// One with a `kid` is tried for the tokens of that `kid` and those
  /// without one, as [keys] are. A `kid` chooses keys and proves nothing
  /// (a token without one is tried against every key), so this verifies
  /// no token that the same key would not verify without its `kid`.
  final List<JwtKey> previousKeys;

  /// Clock skew tolerated for `exp`/`nbf`/`iat`.
  final Duration leeway;

  /// When set, `iss` is added on sign and required on verify.
  final String? issuer;

  /// When set, `aud` is added on sign and required on verify: as the claim
  /// itself or in its list, which must hold texts only.
  final String? audience;

  /// Claims a token must carry to verify (tymon/jwt-auth's
  /// `required_claims`): present and not null, for `exp`, `nbf` and `iat` a
  /// finite NumericDate within [DateTime]'s range, and for `sub` one that
  /// [JwtClaims.subject] reads, a text or an integer. Empty by default:
  /// a token without `exp` then never expires, as with firebase/php-jwt.
  final List<String> requiredClaims;

  final DateTime Function() _clock;

  /// Signs [claims]. Missing `iat` is filled in; `iss`/`aud` are added from
  /// the codec configuration when absent.
  Future<String> sign(Map<String, Object?> claims, {JwtKey? key}) async {
    final signingKey = key ?? keys.first;
    final header = <String, Object?>{
      'alg': signingKey.algorithm.header,
      'typ': 'JWT',
      if (signingKey.kid != null) 'kid': signingKey.kid,
    };
    final payload = <String, Object?>{
      if (issuer != null) 'iss': issuer,
      if (audience != null) 'aud': audience,
      'iat': _clock().millisecondsSinceEpoch ~/ 1000,
      ...claims,
    };
    final input =
        '${_encode(utf8.encode(jsonEncode(header)))}.'
        '${_encode(utf8.encode(jsonEncode(payload)))}';
    final signature = await _sign(signingKey, utf8.encode(input));
    return '$input.${_encode(signature)}';
  }

  /// Throws a [ConfigException] when the key that signs is an Ed25519 key
  /// whose public key does not verify [token], the first it signed: nobody
  /// could use one. ES256 keys are compared where they are made.
  Future<void> _checkPair(String token) async {
    final key = keys.first;
    final end = token.lastIndexOf('.');
    if (!await _verify(
      key,
      utf8.encode(token.substring(0, end)),
      _segment(token.substring(end + 1)),
    )) {
      throw const ConfigException(
        'The Ed25519 public key (JWT_PUBLIC_KEY) is not that of the private '
        'seed (JWT_PRIVATE_KEY): no token signed with it would verify. '
        'Take both from one pair, as `Ed25519JwtKey.generate()` makes it.',
      );
    }
    _pairs[key] = true;
  }

  /// Verifies signature and time claims; throws [JwtException] otherwise,
  /// and nothing else for any token. The segments must be base64url without
  /// padding (RFC 7515 §2). A token with a `crit` header, whatever
  /// it holds, or with a `b64` other than true is refused, since the codec
  /// knows no critical extension (RFC 7515 §4.1.11, RFC 7797 §7);
  /// [decodeUnverified] still reads it. [checkTimes] false skips `exp`,
  /// `nbf` and `iat` (a token still signed by a key of the ring, as for
  /// revoking one that has expired).
  Future<JwtClaims> verify(String token, {bool checkTimes = true}) async {
    final parts = token.split('.');
    if (parts.length != 3) {
      throw const JwtException('Malformed token.');
    }
    final Map<String, Object?> header;
    final Map<String, Object?> payload;
    final List<int> signature;
    try {
      header = _headers.read(parts[0]);
      payload = _json(parts[1]);
      signature = _segment(parts[2]);
    } on FormatException {
      throw const JwtException('Malformed token.');
    }
    if (header.containsKey('crit') ||
        (header.containsKey('b64') && header['b64'] != true)) {
      throw const JwtException('Unsupported critical header.');
    }
    final alg = header['alg'];
    if (alg is! String || alg == 'none') {
      throw const JwtException('Unsupported or missing alg header.');
    }
    // As it is registered (RFC 7518 §3.1), in this case: only a setting is
    // read leniently, by [JwtAlgorithm.parse].
    final algorithm = JwtAlgorithm.values
        .where((a) => a.header == alg)
        .firstOrNull;
    if (algorithm == null) {
      throw JwtException('Unsupported algorithm [$alg].');
    }
    final kid = switch (header['kid']) {
      null => null,
      final String value => value,
      _ => throw const JwtException('Malformed token.'),
    };
    final candidates = [
      ...keys.where(
        (k) => k.algorithm == algorithm && (kid == null || k.kid == kid),
      ),
      ...previousKeys.where(
        (k) =>
            k.algorithm == algorithm &&
            (kid == null || k.kid == null || k.kid == kid),
      ),
    ];
    if (candidates.isEmpty) {
      throw const JwtException('No key matches the token.');
    }
    final input = utf8.encode('${parts[0]}.${parts[1]}');
    var valid = false;
    for (final key in candidates) {
      final verified = _verify(key, input, signature);
      if (verified is Future<bool> ? await verified : verified) {
        valid = true;
        break;
      }
    }
    if (!valid) {
      throw const JwtException('Invalid signature.');
    }
    // A required claim must be there (an empty text counts, as in
    // tymon/jwt-auth, whose `hasAllClaims` checks for the key).
    for (final claim in requiredClaims) {
      final value = payload[claim];
      final missing = switch (claim) {
        'exp' || 'nbf' || 'iat' => value is! num || !value.isFinite,
        // Whoever requires it reads the subject without asking for null,
        // which as a condition of a query finds the users who have none.
        'sub' => JwtClaims._subjectOf(value) == null,
        _ => value == null,
      };
      if (missing) {
        throw JwtException('The token has no [$claim] claim.');
      }
    }
    // A time claim that is there must be a number, whether the times are
    // checked or not: one that is not would otherwise be skipped, and a
    // token with `exp: "x"` never expire (firebase/php-jwt v7.2.1 refuses
    // it the same way, `JWT.php` 134-141). `null` is no number either (RFC
    // 7519 §4.1.4).
    for (final claim in const ['exp', 'nbf', 'iat']) {
      if (!payload.containsKey(claim)) {
        continue;
      }
      final value = payload[claim];
      if (value is! num || !value.isFinite) {
        throw JwtException('The token [$claim] claim is not a number.');
      }
      if (JwtClaims._time(value) == null) {
        throw JwtException('The token [$claim] claim is not a date.');
      }
    }
    if (checkTimes) {
      _checkTimeClaims(payload);
    }
    if (issuer != null && payload['iss'] != issuer) {
      throw const JwtException('Invalid issuer.');
    }
    if (audience != null) {
      final aud = payload['aud'];
      final ok = aud is List<Object?>
          // Texts only (RFC 7519 §4.1.3): a list with anything else is no
          // audience, whatever else it holds.
          ? aud.every((entry) => entry is String) && aud.contains(audience)
          : aud == audience;
      if (!ok) {
        throw const JwtException('Invalid audience.');
      }
    }
    return JwtClaims._(payload, header, '${parts[0]}.${parts[1]}');
  }

  /// Decodes header and payload without verifying anything. They must be
  /// base64url without padding, as for [verify].
  static ({Map<String, Object?> header, Map<String, Object?> payload})
  decodeUnverified(String token) {
    final parts = token.split('.');
    if (parts.length != 3) {
      throw const JwtException('Malformed token.');
    }
    try {
      return (header: _json(parts[0]), payload: _json(parts[1]));
    } on FormatException {
      throw const JwtException('Malformed token.');
    }
  }

  void _checkTimeClaims(Map<String, Object?> payload) {
    final now = _clock().millisecondsSinceEpoch / 1000;
    final skew = leeway.inMilliseconds / 1000;
    final exp = payload['exp'];
    if (exp is num && now - skew >= exp) {
      throw const JwtException('Token has expired.');
    }
    final nbf = payload['nbf'];
    if (nbf is num && now + skew < nbf) {
      throw const JwtException('Token is not yet valid.');
    }
    final iat = payload['iat'];
    if (iat is num && now + skew < iat) {
      throw const JwtException('Token was issued in the future.');
    }
  }

  Future<List<int>> _sign(JwtKey key, Uint8List input) async {
    switch (key) {
      case HmacJwtKey():
        return key._mac.convert(input);
      case Ed25519JwtKey():
        final seed = key.seed;
        if (seed == null) {
          throw const ConfigException(
            'This Ed25519 key has no private seed and cannot sign.',
          );
        }
        // With the Dart implementation the key pair is derived from the
        // seed at the first signature of the key, not for every token.
        return signEd25519(key, seed, input);
      case Es256JwtKey(:final _privateKey):
        if (_privateKey == null) {
          throw const ConfigException(
            'This ES256 key has no private key and cannot sign.',
          );
        }
        return es256Sign(_privateKey, input);
      case RsaJwtKey():
        throw const ConfigException(
          'RS256 keys only verify; Daravel signs with HS256, EdDSA or '
          'ES256.',
        );
    }
  }

  FutureOr<bool> _verify(JwtKey key, Uint8List input, List<int> signature) {
    switch (key) {
      case HmacJwtKey():
        final expected = key._mac.convert(input);
        return constantTimeBytesEquals(expected, signature);
      case Ed25519JwtKey():
        if (signature.length != 64) {
          return false;
        }
        return verifyEd25519(key.publicKey, input, signature);
      case Es256JwtKey():
        return es256Verify(key._publicKey, input, signature);
      case RsaJwtKey():
        return rs256Verify(key.modulus, key.exponent, input, signature);
    }
  }

  /// Whether [_checkPair] has yet to be asked about the key that signs.
  bool get _isPairOpen =>
      keys.first is Ed25519JwtKey && _pairs[keys.first] == null;

  /// The Ed25519 keys whose first signature their own public key verified.
  static final Expando<bool> _pairs = Expando<bool>('Ed25519 key that fits');

  static final _LastHeader _headers = _LastHeader();

  static Map<String, Object?> _json(String segment) {
    final decoded = decodeUntrustedJson(_segment(segment));
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('JWT segment is not a JSON object.');
    }
    return decoded;
  }

  static String _encode(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  /// The bytes of a segment of a token: base64url without padding (RFC 7515
  /// §2), so that a token has one spelling. The decoder of `dart:convert`
  /// alone reads the standard alphabet and padding too.
  static List<int> _segment(String segment) {
    for (var i = 0; i < segment.length; i++) {
      final unit = segment.codeUnitAt(i);
      final ok =
          (unit >= 0x61 && unit <= 0x7a) ||
          (unit >= 0x41 && unit <= 0x5a) ||
          (unit >= 0x30 && unit <= 0x39) ||
          unit == 0x2d ||
          unit == 0x5f;
      if (!ok) {
        throw const FormatException('Not unpadded base64url.');
      }
    }
    return _decode(segment);
  }

  /// The bytes of a member of a JSON Web Key, padded or not.
  static List<int> _decode(String segment) =>
      base64Url.decode(segment.padRight((segment.length + 3) ~/ 4 * 4, '='));

  static DateTime _utcNow() => Clock.now().toUtc();
}

/// The header of the token before, read again only when the next token has
/// another: the tokens of one key begin with the same text.
final class _LastHeader {
  String? _segment;
  Map<String, Object?> _fields = const <String, Object?>{};

  /// The fields of the header [segment], in a map of the caller's own.
  Map<String, Object?> read(String segment) {
    if (segment != _segment) {
      final fields = JwtCodec._json(segment);
      if (fields.values.any((value) => value is Map || value is List)) {
        // Not one of ours, and not to be shared between two callers.
        return fields;
      }
      _fields = fields;
      _segment = segment;
    }
    return <String, Object?>{..._fields};
  }
}

/// Revoked token ids (`jti`) until their expiry. A token whose issuer wrote
/// no `jti` has the id `sha256:` and 43 characters, made from what is signed.
abstract interface class JwtDenylist {
  /// Revokes the token [jti] until [expiresAt]. A token without `exp` never
  /// stops verifying by itself, so its id must be kept without an end: it
  /// comes with the last second of the year 9999, which a denylist whose
  /// storage ends before that (a MySQL `TIMESTAMP`, in 2038) must hold to
  /// what it can store.
  Future<void> add(String jti, DateTime expiresAt);

  /// Whether the token [jti] is revoked.
  Future<bool> contains(String jti);
}

/// In-memory denylist of one isolate, for tests and single-isolate tools:
/// with `APP_ISOLATES` > 1 a token revoked on one isolate stays valid on
/// the others. Applications get a shared one by default (`auth.jwt`).
final class MemoryJwtDenylist implements JwtDenylist {
  /// Revoked token ids in this isolate's memory; [clock] is for tests.
  MemoryJwtDenylist({DateTime Function()? clock}) : _clock = clock ?? _utcNow;

  final Map<String, DateTime> _entries = <String, DateTime>{};
  final DateTime Function() _clock;

  @override
  Future<void> add(String jti, DateTime expiresAt) async {
    _prune();
    _entries[jti] = expiresAt;
  }

  @override
  Future<bool> contains(String jti) async {
    _prune();
    return _entries.containsKey(jti);
  }

  void _prune() {
    final now = _clock();
    _entries.removeWhere((_, exp) => !exp.isAfter(now));
  }

  static DateTime _utcNow() => Clock.now().toUtc();
}

/// Stateless bearer-JWT guard: `sub` is the user's identifier.
///
/// With [subjectClass], tokens are interchangeable with tymon/jwt-auth's
/// (Laravel's `jwt` guard with `lock_subject`): issued tokens carry `prv`,
/// the sha1 of the model class name, plus `nbf` and `iss`, which tymon
/// requires; a token whose `prv` names another model is refused, and one
/// without `prv` is accepted, as tymon does.
final class JwtGuard<T extends Authenticatable> extends RequestGuard<T> {
  /// A guard reading `Authorization: Bearer <jwt>`.
  JwtGuard({
    required super.name,
    required UserProvider<T> provider,
    required this.codec,
    this.ttl = const Duration(minutes: 60),
    this.denylist,
    this.subjectClass,
    this.issuerClaim,
    DateTime Function()? clock,
  }) : _clock = clock ?? _utcNow,
       super(provider: provider);

  /// The Laravel model class of the subject (`App\Models\User`); `null` or
  /// empty for Daravel's own tokens, without `prv`.
  final String? subjectClass;

  /// The `iss` written into issued tokens when the codec has no issuer of
  /// its own; not checked on verify.
  final String? issuerClaim;

  /// Whether tokens are locked to [subjectClass] (tymon's `lock_subject`).
  bool get locksSubject => subjectClass?.isNotEmpty ?? false;

  /// tymon/jwt-auth's `prv` for [subjectClass]: `sha1(get_class($model))`
  /// (tymon/jwt-auth 2.2.1, `src/JWT.php`, `hashSubjectModel`).
  String? get subjectHash => locksSubject
      ? crypto.sha1.convert(utf8.encode(subjectClass!)).toString()
      : null;

  /// Signs and verifies the tokens.
  final JwtCodec codec;

  /// Default lifetime of issued tokens.
  final Duration ttl;

  /// Optional revocation list checked on every request.
  final JwtDenylist? denylist;

  final DateTime Function() _clock;

  /// The user provider.
  UserProvider<T> get users => provider!;

  @override
  Future<T?> resolveUser(Request request) async {
    final bearer = bearerTokenOf(request);
    if (bearer == null || bearer.isEmpty) {
      return null;
    }
    final JwtClaims claims;
    try {
      claims = await codec.verify(bearer);
    } on JwtException {
      return null;
    }
    final prv = claims['prv'];
    if (locksSubject && prv != null && prv != subjectHash) {
      return null;
    }
    if (denylist case final list?) {
      final id = claims._revocationId;
      if (id != null && await list.contains(id)) {
        return null;
      }
    }
    final sub = claims.subject;
    if (sub == null) {
      return null;
    }
    // A number only where it is the same text again: `0007` is another key
    // than `7` where keys are texts.
    final number = int.tryParse(sub);
    final user = await users.retrieveById(
      number != null && '$number' == sub ? number : sub,
    );
    if (user == null) {
      return null;
    }
    AuthScope.state().setToken(name, claims);
    return user;
  }

  /// Issues a signed token for [user] with `sub`, `iat`, `exp`, `jti`, and
  /// with [subjectClass] also `nbf`, `prv` and `iss` (tymon's claims).
  /// `nbf` and `iss` are written too when the codec requires them
  /// ([JwtCodec.requiredClaims]), so the guard's own tokens verify.
  ///
  /// A [ConfigException] when the codec signs with an Ed25519 key of two
  /// halves that do not belong together, which the first token shows.
  Future<String> issue(
    Authenticatable user, {
    Duration? ttl,
    Map<String, Object?> claims = const <String, Object?>{},
  }) async {
    final now = _clock();
    final expires = now.add(ttl ?? this.ttl);
    final iat = now.millisecondsSinceEpoch ~/ 1000;
    final required = codec.requiredClaims;
    final token = await codec.sign(<String, Object?>{
      if ((locksSubject || required.contains('iss')) && codec.issuer == null)
        'iss': issuerClaim ?? '',
      'sub': user.authIdentifier.toString(),
      'iat': iat,
      'exp': expires.millisecondsSinceEpoch ~/ 1000,
      if (locksSubject || required.contains('nbf')) 'nbf': iat,
      'jti': _jti(),
      if (locksSubject) 'prv': subjectHash,
      ...claims,
    });
    if (codec._isPairOpen) {
      await codec._checkPair(token);
    }
    return token;
  }

  /// Claims of the token this guard authenticated the current request
  /// with, or null: a request this guard did not authenticate has none
  /// here, whatever token another guard authenticated it with.
  Future<JwtClaims?> claims() async {
    await user();
    final token = AuthScope.state().tokenOf(name);
    return token is JwtClaims ? token : null;
  }

  /// Revokes [token] (defaults to the token this guard authenticated the
  /// current request with, [claims]; without one nothing is revoked) via
  /// the denylist until it expires, or for good when it has no `exp`.
  /// Throws [StateError] without a denylist.
  ///
  /// A [token] given is verified first: its signature must be one of the
  /// ring's (an expired token may still be revoked), or [JwtException] is
  /// thrown, as for a `jti` that is not a string or an `exp` no date
  /// holds. Before, its `jti` was read unverified, so a forged token could
  /// revoke someone else's. A token of an issuer that writes no `jti` is
  /// revoked by what is signed ([JwtDenylist]).
  ///
  /// Runs to its end also when the request is cancelled meanwhile
  /// ([CancellationToken.uncancellable]).
  Future<void> invalidate([String? token]) =>
      CancellationToken.uncancellable(() => _invalidate(token));

  Future<void> _invalidate(String? token) async {
    final list = denylist;
    if (list == null) {
      throw StateError(
        'JwtGuard [$name] has no denylist; register it with auth.jwt(...) '
        '(a denylist shared by every isolate) or pass one.',
      );
    }
    final JwtClaims? current = token == null
        ? await claims()
        : await codec.verify(token, checkTimes: false);
    if (current == null) {
      return;
    }
    final rawJti = current['jti'];
    if (rawJti != null && rawJti is! String) {
      throw const JwtException('The token jti is not a string.');
    }
    if (current['exp'] != null && current.expiresAt == null) {
      throw const JwtException('The token exp is not a date.');
    }
    final id = current._revocationId;
    if (id == null) {
      // Claims that the application set itself (AuthState.setToken).
      throw const JwtException('Claims without a jti cannot be revoked.');
    }
    // Verification accepts a token up to the leeway after `exp`.
    final expires = current.expiresAt;
    await list.add(
      id,
      expires == null ? _noExpiry : _laterWithin(expires, codec.leeway),
    );
    if (token == null) {
      forgetUser();
    }
  }

  /// The end of a token without `exp`: a `DATETIME` holds it, unlike
  /// [JwtClaims._maxMs].
  static final DateTime _noExpiry = DateTime.utc(9999, 12, 31, 23, 59, 59);

  /// [time] plus [duration], held to the latest instant a [DateTime] holds:
  /// a claim's `exp` near it plus the leeway would not fit.
  static DateTime _laterWithin(DateTime time, Duration duration) {
    final ms = time.millisecondsSinceEpoch;
    return ms > JwtClaims._maxMs - duration.inMilliseconds
        ? DateTime.fromMillisecondsSinceEpoch(JwtClaims._maxMs, isUtc: true)
        : time.add(duration);
  }

  static String _jti() {
    final random = Random.secure();
    return base64Url
        .encode(List<int>.generate(16, (_) => random.nextInt(256)))
        .replaceAll('=', '');
  }

  static DateTime _utcNow() => Clock.now().toUtc();
}
