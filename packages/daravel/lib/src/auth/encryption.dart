import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart' as cg;

import '../foundation/exceptions.dart';
import '../foundation/php_serialize.dart';
import 'hashing.dart' show constantTimeEquals;

/// Symmetric ciphers supported by [Encrypter].
enum EncryptionCipher {
  /// AES-256-GCM (opt in with `APP_CIPHER=AES-256-GCM`). Payload
  /// `{iv, value, mac: "", tag}`, the shape Laravel emits for its
  /// `aes-256-gcm` cipher.
  aes256gcm,

  /// AES-256-CBC + HMAC-SHA256, encrypt-then-MAC (default, ADR-024, like
  /// Laravel's `APP_CIPHER`):
  /// byte-compatible with Laravel's `aes-256-cbc` payloads
  /// (`{iv, value, mac, tag: ""}`), for values shared across a
  /// Laravel ⇄ Daravel deployment (BLUEPRINT_V2 §4.4).
  aes256cbc;

  /// Parses Laravel's `APP_CIPHER` names (`AES-256-CBC`, `aes-256-gcm`).
  static EncryptionCipher parse(String name) =>
      switch (name.trim().toLowerCase()) {
        'aes-256-cbc' => .aes256cbc,
        'aes-256-gcm' => .aes256gcm,
        _ => throw EncryptException(
          'Unsupported cipher [$name]; use AES-256-CBC or AES-256-GCM.',
        ),
      };
}

/// Raised when a payload is malformed, was tampered with or was encrypted
/// with an unknown key.
final class DecryptException extends DaravelException {
  /// A payload that cannot be decrypted: tampered with, or made with
  /// another key.
  const DecryptException(super.message);
}

/// Raised for invalid keys.
final class EncryptException extends DaravelException {
  /// A value that cannot be encrypted.
  const EncryptException(super.message);
}

/// Authenticated symmetric encryption keyed by `APP_KEY` (§7.6.1).
///
/// Payloads are `base64(json({"iv","value","mac","tag"}))` like Laravel's,
/// so [encryptString] output can be read by a Laravel app sharing the key
/// configured with the same cipher. Like Laravel, the default is AES-256-CBC
/// (ADR-024); `APP_CIPHER=AES-256-GCM` selects GCM.
/// Decryption accepts either payload shape.
/// [encrypt]/[decrypt] carry arbitrary values as PHP `serialize()` text, as
/// Laravel's `Crypt::encrypt` does, so both runtimes read each other's
/// payloads; a payload made by Daravel 1.17 or earlier (JSON inside) is
/// still decrypted. A value whose arrays and objects nest deeper than
/// [phpSerializeMaxDepth] levels is neither written ([encrypt] throws
/// [ArgumentError]) nor read ([decrypt] throws [DecryptException]); PHP
/// itself reads 4096 levels by default.
final class Encrypter {
  /// An encrypter with the application key, compatible with Laravel's
  /// `Crypt` payloads.
  Encrypter(
    List<int> key, {
    List<List<int>> previousKeys = const <List<int>>[],
    this.cipher = .aes256cbc,
  }) : _keys = <List<int>>[key, ...previousKeys] {
    for (final k in _keys) {
      if (k.length != 32) {
        throw EncryptException(
          'Encryption keys must be 32 bytes for AES-256; got ${k.length}.',
        );
      }
    }
  }

  /// Builds an encrypter from `APP_KEY` (`base64:...`) and optional
  /// `APP_PREVIOUS_KEYS` (comma separated) for graceful key rotation.
  factory Encrypter.fromAppKey(
    String appKey, {
    Iterable<String> previousKeys = const <String>[],
    EncryptionCipher cipher = .aes256cbc,
  }) => Encrypter(
    parseKey(appKey),
    previousKeys: previousKeys
        .where((k) => k.trim().isNotEmpty)
        .map(parseKey)
        .toList(),
    cipher: cipher,
  );

  final List<List<int>> _keys;

  /// The cipher: AES-256-CBC (Laravel's default) or AES-256-GCM.
  final EncryptionCipher cipher;

  /// The active (first) key.
  List<int> get key => _keys.first;

  /// Every key that decrypts: the active one first, then
  /// `APP_PREVIOUS_KEYS` (Laravel's `getAllKeys()`).
  List<List<int>> get keys => List.unmodifiable(_keys);

  /// Decodes `base64:<key>` (or raw base64) into bytes.
  static List<int> parseKey(String value) {
    final raw = value.startsWith('base64:') ? value.substring(7) : value;
    try {
      return base64.decode(raw.trim());
    } on FormatException {
      throw const EncryptException(
        'APP_KEY must be a base64 encoded 32-byte key (`base64:...`). '
        'Generate one with `dartisan key:generate`.',
      );
    }
  }

  /// Generates a fresh `base64:<32 random bytes>` key.
  static String generateKey() => 'base64:${base64.encode(_randomBytes(32))}';

  /// Serializes [value] as PHP `serialize()` would (Laravel's
  /// `Crypt::encrypt`) then encrypts it: maps and lists become PHP arrays,
  /// so a Laravel application with the same key reads the value back.
  ///
  /// A value that cannot be serialized (a type the format has no form for,
  /// a value nested deeper than [phpSerializeMaxDepth] levels, or one that
  /// holds itself) throws [ArgumentError] before anything is encrypted: the
  /// call itself throws, no future is returned.
  Future<String> encrypt(Object? value) => encryptString(phpSerialize(value));

  /// Decrypts a payload produced by [encrypt] or by Laravel's
  /// `Crypt::encrypt` and unserializes it (a PHP array with keys 0..n-1 is
  /// a `List`, any other a `Map<String, Object?>`, an object a
  /// [PhpObject]). A JSON payload from Daravel 1.17 or earlier is decoded
  /// as before. A decrypted text that is not readable, one nested deeper
  /// than [phpSerializeMaxDepth] levels among them, throws
  /// [DecryptException].
  Future<T> decrypt<T>(String payload) async {
    final text = await decryptString(payload);
    final Object? decoded;
    try {
      decoded = looksPhpSerialized(text)
          ? phpUnserialize(text)
          : jsonDecode(text);
    } on FormatException catch (error) {
      throw DecryptException(
        'Decrypted value is not readable: ${error.message}',
      );
    }
    if (decoded is! T) {
      throw DecryptException(
        'Decrypted value is ${decoded.runtimeType}, expected $T.',
      );
    }
    return decoded;
  }

  /// Encrypts [value] with the active key.
  Future<String> encryptString(String value) async {
    final plain = utf8.encode(value);
    final secret = cg.SecretKey(key);
    final Map<String, String> payload;
    switch (cipher) {
      case .aes256gcm:
        final iv = _randomBytes(12);
        final box = await cg.AesGcm.with256bits().encrypt(
          plain,
          secretKey: secret,
          nonce: iv,
        );
        payload = <String, String>{
          'iv': base64.encode(iv),
          'value': base64.encode(box.cipherText),
          'mac': '',
          'tag': base64.encode(box.mac.bytes),
        };
      case .aes256cbc:
        final iv = _randomBytes(16);
        final box = await cg.AesCbc.with256bits(
          macAlgorithm: cg.MacAlgorithm.empty,
        ).encrypt(plain, secretKey: secret, nonce: iv);
        final ivB64 = base64.encode(iv);
        final valueB64 = base64.encode(box.cipherText);
        payload = <String, String>{
          'iv': ivB64,
          'value': valueB64,
          'mac': _hmac(key, '$ivB64$valueB64'),
          'tag': '',
        };
    }
    return base64.encode(utf8.encode(jsonEncode(payload)));
  }

  /// Decrypts [payload], trying the active key first and then every
  /// previous key. Tampering, truncation or an unknown key throw
  /// [DecryptException].
  Future<String> decryptString(String payload) async {
    final parsed = _parsePayload(payload);
    for (final candidate in _keys) {
      final result = await _tryDecrypt(parsed, candidate);
      if (result != null) {
        return result;
      }
    }
    throw const DecryptException(
      'The payload is invalid or the MAC/tag is invalid.',
    );
  }

  Future<String?> _tryDecrypt(
    Map<String, Object?> payload,
    List<int> candidate,
  ) async {
    final Uint8List iv;
    final Uint8List value;
    try {
      iv = base64.decode(payload['iv']! as String);
      value = base64.decode(payload['value']! as String);
    } on FormatException {
      throw const DecryptException('The payload is invalid.');
    }
    // Both checked by _parsePayload.
    final tag = payload['tag'] as String? ?? '';
    final mac = payload['mac']! as String;
    final secret = cg.SecretKey(candidate);
    try {
      if (tag.isNotEmpty) {
        if (iv.length != 12) {
          return null;
        }
        final plain = await cg.AesGcm.with256bits().decrypt(
          cg.SecretBox(value, nonce: iv, mac: cg.Mac(base64.decode(tag))),
          secretKey: secret,
        );
        return utf8.decode(plain);
      }
      if (iv.length != 16) {
        return null;
      }
      final expected = _hmac(candidate, '${payload['iv']}${payload['value']}');
      if (!constantTimeEquals(expected, mac)) {
        return null;
      }
      final plain =
          await cg.AesCbc.with256bits(macAlgorithm: cg.MacAlgorithm.empty)
              .decrypt(
                cg.SecretBox(value, nonce: iv, mac: cg.Mac.empty),
                secretKey: secret,
              );
      return utf8.decode(plain);
    } on cg.SecretBoxAuthenticationError {
      return null;
    } on cg.SecretBoxPaddingError {
      return null;
    } on FormatException {
      return null;
    }
  }

  static Map<String, Object?> _parsePayload(String payload) {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(base64.decode(payload)));
    } on FormatException {
      throw const DecryptException('The payload is invalid.');
    }
    // Laravel's validPayload: iv, value and mac are strings, and tag is one
    // when set. Any other shape is refused here, as a DecryptException:
    // a payload comes from outside (a cookie, an X-XSRF-TOKEN header), so
    // nothing else may escape from decrypting it.
    final tag = decoded is Map<String, Object?> ? decoded['tag'] : null;
    if (decoded is! Map<String, Object?> ||
        decoded['iv'] is! String ||
        decoded['value'] is! String ||
        decoded['mac'] is! String ||
        (tag != null && tag is! String)) {
      throw const DecryptException('The payload is invalid.');
    }
    return decoded;
  }

  static String _hmac(List<int> key, String data) =>
      crypto.Hmac(crypto.sha256, key).convert(utf8.encode(data)).toString();

  static Uint8List _randomBytes(int length) {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(length, (_) => random.nextInt(256)),
    );
  }
}
