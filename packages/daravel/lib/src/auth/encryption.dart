import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../foundation/exceptions.dart';
import '../foundation/hmac_sha256.dart';
import '../foundation/native_cipher.dart';
import '../foundation/php_serialize.dart';
import '../foundation/secure_random.dart';
import '../foundation/string_encrypter.dart';
import '../foundation/untrusted_json.dart';
import 'aes.dart';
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
final class Encrypter implements StringEncrypter {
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

  /// The HMAC under each of [_keys], made at its first use.
  late final List<HmacSha256?> _macs = List.filled(_keys.length, null);

  HmacSha256 _macOf(int index) {
    final key = _keys[index];
    final known = _macs[index];
    return known != null && known.isFor(key)
        ? known
        : _macs[index] = HmacSha256(key);
  }

  /// The cipher: AES-256-CBC (Laravel's default) or AES-256-GCM.
  final EncryptionCipher cipher;

  /// The active (first) key.
  List<int> get key => _keys.first;

  /// Every key that decrypts: the active one first, then
  /// `APP_PREVIOUS_KEYS` (Laravel's `getAllKeys()`).
  List<List<int>> get keys => List.unmodifiable(_keys);

  @override
  bool get hasPreviousKeys => _keys.length > 1;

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
  static String generateKey() =>
      'base64:${base64.encode(secureRandomBytes(32))}';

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
    switch (cipher) {
      case .aes256gcm:
        final iv = secureRandomBytes(12);
        final sealed = aesGcmEncrypt(NativeCipher.instance, key, iv, plain);
        final (:cipherText, :tag) = sealed is Future<AesGcmBox>
            ? await sealed
            : sealed;
        final payload = <String, String>{
          'iv': base64.encode(iv),
          'value': base64.encode(cipherText),
          'mac': '',
          'tag': base64.encode(tag),
        };
        return base64.encode(utf8.encode(jsonEncode(payload)));
      case .aes256cbc:
        final iv = secureRandomBytes(16);
        final value = aesCbcEncrypt(NativeCipher.instance, key, iv, plain);
        return _cbcPayload(
          iv,
          value is Future<Uint8List> ? await value : value,
        );
    }
  }

  /// [encryptString], done when it returns: for a text of the size of a
  /// column, since nothing else runs meanwhile.
  @override
  String encryptStringSync(String value) => _atOnce(() => encryptString(value));

  /// [decryptString], done when it returns, as [encryptStringSync].
  @override
  String decryptStringSync(String payload) =>
      _atOnce(() => decryptString(payload));

  /// What [work] gives. Its steps wait for nothing outside the isolate, no
  /// timer and no port: the implementation in Dart of
  /// `package:cryptography` has futures for the sake of others that do. So
  /// they are run here, one after the other, until it is done.
  static String _atOnce(Future<String> Function() work) {
    final steps = Queue<void Function()>();
    String? done;
    (Object, StackTrace)? failed;
    Zone.current
        .fork(
          specification: ZoneSpecification(
            scheduleMicrotask: (_, _, zone, step) =>
                steps.add(() => zone.run(step)),
          ),
        )
        .run(
          () => unawaited(
            work().then<void>(
              (text) => done = text,
              onError: (Object error, StackTrace trace) =>
                  failed = (error, trace),
            ),
          ),
        );
    while (steps.isNotEmpty) {
      steps.removeFirst()();
    }
    if (failed case (final error, final trace)) {
      Error.throwWithStackTrace(error, trace);
    }
    return done ?? (throw StateError('The cipher waits for something else.'));
  }

  /// The payload of a CBC box: `jsonEncode` of the four texts, none of
  /// which has a character it escapes, put together as bytes.
  String _cbcPayload(Uint8List iv, Uint8List cipherText) {
    final ivText = base64.encode(iv);
    final valueText = base64.encode(cipherText);
    final signed = Uint8List(ivText.length + valueText.length);
    _put(valueText, signed, _put(ivText, signed, 0));
    final mac = _macOf(0).hex(signed);
    final json = Uint8List(
      _ivOpens.length +
          ivText.length +
          _valueOpens.length +
          valueText.length +
          _macOpens.length +
          mac.length +
          _tagEmpty.length,
    );
    var at = 0;
    for (final part in [
      _ivOpens,
      ivText,
      _valueOpens,
      valueText,
      _macOpens,
      mac,
      _tagEmpty,
    ]) {
      at = _put(part, json, at);
    }
    return base64.encode(json);
  }

  static const String _ivOpens = '{"iv":"';
  static const String _valueOpens = '","value":"';
  static const String _macOpens = '","mac":"';
  static const String _tagEmpty = '","tag":""}';

  /// Puts [text], all ASCII, into [bytes] from [at], and returns its end.
  static int _put(String text, Uint8List bytes, int at) {
    for (var i = 0; i < text.length; i++) {
      bytes[at + i] = text.codeUnitAt(i);
    }
    return at + text.length;
  }

  /// Decrypts [payload], trying the active key first and then every
  /// previous key. Tampering, truncation or an unknown key throw
  /// [DecryptException].
  Future<String> decryptString(String payload) async {
    final parsed = _parsePayload(payload);
    for (var i = 0; i < _keys.length; i++) {
      final answer = _tryDecrypt(parsed, i);
      final result = answer is Future<String?> ? await answer : answer;
      if (result != null) {
        return result;
      }
    }
    throw const DecryptException(
      'The payload is invalid or the MAC/tag is invalid.',
    );
  }

  /// The text of [payload] under the key at [index]; null when that is not
  /// its key or it was changed, whichever part does not fit.
  FutureOr<String?> _tryDecrypt(_Payload payload, int index) {
    final candidate = _keys[index];
    final Uint8List iv;
    final Uint8List value;
    try {
      iv = base64.decode(payload.iv);
      value = base64.decode(payload.value);
    } on FormatException {
      throw const DecryptException('The payload is invalid.');
    }
    final (iv: ivText, value: valueText, :mac, :tag) = payload;
    final library = NativeCipher.instance;
    final FutureOr<Uint8List?> clear;
    if (tag.isNotEmpty) {
      final Uint8List tagBytes;
      try {
        tagBytes = base64.decode(tag);
      } on FormatException {
        return null;
      }
      if (iv.length != 12 || tagBytes.length != 16) {
        return null;
      }
      clear = aesGcmDecrypt(library, candidate, iv, value, tagBytes);
    } else {
      if (iv.length != 16) {
        return null;
      }
      // Base64 was read out of both: they are ASCII.
      final signed = Uint8List(ivText.length + valueText.length);
      _put(valueText, signed, _put(ivText, signed, 0));
      // Nothing is decrypted, and no padding looked at, before the MAC is
      // right.
      if (!constantTimeEquals(_macOf(index).hex(signed), mac)) {
        return null;
      }
      clear = aesCbcDecrypt(library, candidate, iv, value);
    }
    return clear is Future<Uint8List?> ? clear.then(_textOf) : _textOf(clear);
  }

  /// The text of [bytes], also with a byte order mark in front, which
  /// `utf8.decode` leaves out: PHP has the text back as it was given. A
  /// [FormatException] when they are not UTF-8.
  @internal
  static String decodeText(List<int> bytes) {
    final text = utf8.decode(bytes);
    return bytes.length >= 3 &&
            bytes[0] == 0xef &&
            bytes[1] == 0xbb &&
            bytes[2] == 0xbf
        ? '\uFEFF$text'
        : text;
  }

  static String? _textOf(Uint8List? clear) {
    if (clear == null) {
      return null;
    }
    try {
      return decodeText(clear);
    } on FormatException {
      return null;
    }
  }

  static _Payload _parsePayload(String payload) {
    Object? decoded;
    try {
      final bytes = base64.decode(payload);
      final plain = _plainPayload(bytes);
      if (plain != null) {
        return plain;
      }
      decoded = decodeUntrustedJson(bytes);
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
    return (
      iv: decoded['iv']! as String,
      value: decoded['value']! as String,
      mac: decoded['mac']! as String,
      tag: tag as String? ?? '',
    );
  }

  /// What [_cbcPayload] made, read as it was written: any other shape, an
  /// escape or a character outside base64 and hex is null, and left to
  /// the JSON decoder.
  static _Payload? _plainPayload(Uint8List bytes) {
    for (final byte in bytes) {
      // Printable ASCII without the backslash.
      if (byte < 0x20 || byte > 0x7e || byte == 0x5c) {
        return null;
      }
    }
    final text = String.fromCharCodes(bytes);
    if (!text.startsWith(_ivOpens)) {
      return null;
    }
    const iv = _ivOpens.length;
    final ivEnd = text.indexOf('"', iv);
    if (ivEnd < 0 || !text.startsWith(_valueOpens, ivEnd)) {
      return null;
    }
    final value = ivEnd + _valueOpens.length;
    final valueEnd = text.indexOf('"', value);
    if (valueEnd < 0 || !text.startsWith(_macOpens, valueEnd)) {
      return null;
    }
    final mac = valueEnd + _macOpens.length;
    final macEnd = text.indexOf('"', mac);
    if (macEnd < 0 || text.substring(macEnd) != _tagEmpty) {
      return null;
    }
    return (
      iv: text.substring(iv, ivEnd),
      value: text.substring(value, valueEnd),
      mac: text.substring(mac, macEnd),
      tag: '',
    );
  }
}

typedef _Payload = ({String iv, String value, String mac, String tag});
