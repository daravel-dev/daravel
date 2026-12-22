import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'p256_encoding.dart';

/// Signs [message] (SHA-256) with the P-256 private key [scalar]; the
/// 64-byte `r || s`, or null when it cannot.
typedef P256Sign = Uint8List? Function(List<int> scalar, List<int> message);

/// Whether the 64-byte `r || s` [signature] is the signature of [message]
/// (SHA-256) by the P-256 point [publicKey]; null when it cannot say.
typedef P256Verify = bool? Function(
  List<int> publicKey,
  List<int> message,
  List<int> signature,
);

/// The uncompressed P-256 point of [scalar]; null when it cannot derive it.
typedef P256PublicKeyOf = Uint8List? Function(List<int> scalar);

/// [p256KnownAnswers], or what stands in for it in a test.
typedef P256KnownAnswers = bool Function({
  required P256Sign sign,
  required P256Verify verify,
  required P256PublicKeyOf publicKeyOf,
});

typedef _D2iPublicNative = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Pointer<Uint8>>,
  Long,
);
typedef _D2iPublic = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Pointer<Uint8>>,
  int,
);
typedef _D2iPrivateNative = Pointer<Void> Function(
  Int,
  Pointer<Void>,
  Pointer<Pointer<Uint8>>,
  Long,
);
typedef _D2iPrivate = Pointer<Void> Function(
  int,
  Pointer<Void>,
  Pointer<Pointer<Uint8>>,
  int,
);
typedef _I2dPublicNative = Int Function(Pointer<Void>, Pointer<Pointer<Uint8>>);
typedef _I2dPublic = int Function(Pointer<Void>, Pointer<Pointer<Uint8>>);
typedef _DigestNative = Pointer<Void> Function();
typedef _FreeNative = Void Function(Pointer<Void>);
typedef _Free = void Function(Pointer<Void>);
typedef _InitNative = Int Function(
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Void>,
);
typedef _Init = int Function(
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Void>,
);
typedef _SignNative = Int Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Size>,
  Pointer<Uint8>,
  Size,
);
typedef _Sign = int Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Size>,
  Pointer<Uint8>,
  int,
);
typedef _VerifyNative = Int Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Size,
  Pointer<Uint8>,
  Size,
);
typedef _Verify = int Function(
  Pointer<Void>,
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
);
typedef _ClearNative = Void Function();
typedef _Clear = void Function();

/// The functions of `libcrypto` that ECDSA P-256 needs (OpenSSL 3).
final class _Libcrypto {
  _Libcrypto(DynamicLibrary library)
    : readPublic = library.lookupFunction<_D2iPublicNative, _D2iPublic>(
        'd2i_PUBKEY',
      ),
      readPrivate = library.lookupFunction<_D2iPrivateNative, _D2iPrivate>(
        'd2i_PrivateKey',
      ),
      writePublic = library.lookupFunction<_I2dPublicNative, _I2dPublic>(
        'i2d_PUBKEY',
      ),
      sha256 = library.lookupFunction<_DigestNative, _DigestNative>(
        'EVP_sha256',
      ),
      freeKey = library.lookupFunction<_FreeNative, _Free>('EVP_PKEY_free'),
      newContext = library.lookupFunction<_DigestNative, _DigestNative>(
        'EVP_MD_CTX_new',
      ),
      freeContext = library.lookupFunction<_FreeNative, _Free>(
        'EVP_MD_CTX_free',
      ),
      signInit = library.lookupFunction<_InitNative, _Init>(
        'EVP_DigestSignInit',
      ),
      sign = library.lookupFunction<_SignNative, _Sign>('EVP_DigestSign'),
      verifyInit = library.lookupFunction<_InitNative, _Init>(
        'EVP_DigestVerifyInit',
      ),
      verify = library.lookupFunction<_VerifyNative, _Verify>(
        'EVP_DigestVerify',
      ),
      clearErrors = library.lookupFunction<_ClearNative, _Clear>(
        'ERR_clear_error',
      );

  final _D2iPublic readPublic;
  final _D2iPrivate readPrivate;
  final _I2dPublic writePublic;
  final Pointer<Void> Function() sha256;
  final _Free freeKey;
  final Pointer<Void> Function() newContext;
  final _Free freeContext;
  final _Init signInit;
  final _Sign sign;
  final _Init verifyInit;
  final _Verify verify;
  final _Clear clearErrors;
}

/// ECDSA P-256 with SHA-256 (ES256) by the system's `libcrypto` (OpenSSL
/// 3, `libcrypto.so.3`), some thirty times as fast as the Dart
/// implementation.
///
/// Linux only, as `NativeCrypt` and `NativeEd25519` are, and turned off by
/// the same `DARAVEL_NATIVE_CRYPT=false`. Where the library is missing,
/// cannot be loaded, lacks a function or fails [p256KnownAnswers] when it
/// is loaded, [available] is false and every call answers null: callers
/// then use the Dart implementation.
///
/// The library is handed only canonical encodings that Daravel builds
/// from bytes it has checked: the SubjectPublicKeyInfo of a point on the
/// curve, the SEC 1 key of a scalar in range, and the shortest DER of
/// `r` and `s`. So it answers for exactly the keys and signatures the Dart
/// implementation is asked about. Its signatures take a random nonce, so
/// they differ from the Dart implementation's (RFC 6979) for the same
/// message; both verify alike. On a few invalid signatures (5 of the
/// Wycheproof vectors) OpenSSL reports an error instead of a refusal, and
/// [verify] answers null.
///
/// Every call builds its key from the bytes it is given and frees it
/// before it returns, zeroing the private key's copy; the error queue
/// OpenSSL keeps per thread is cleared after every call.
abstract final class NativeEcdsaP256 {
  static final _Libcrypto? _library = _load();

  /// `EVP_PKEY_EC` (`NID_X9_62_id_ecPublicKey`).
  static const int _ec = 408;

  /// The longest DER signature of P-256: two integers of 33 bytes.
  static const int _maxSignature = 72;

  /// Whether the library is to be used at all: on Linux, unless
  /// `DARAVEL_NATIVE_CRYPT` is `false` in [environment].
  @visibleForTesting
  static bool wanted({
    required bool linux,
    required Map<String, String> environment,
  }) => linux && environment['DARAVEL_NATIVE_CRYPT'] != 'false';

  static _Libcrypto? _load() =>
      wanted(linux: Platform.isLinux, environment: Platform.environment)
      ? _open('libcrypto.so.3', p256KnownAnswers)
      : null;

  static _Libcrypto? _open(String name, P256KnownAnswers knownAnswers) {
    try {
      final library = _Libcrypto(DynamicLibrary.open(name));
      final answersRight = knownAnswers(
        sign: (scalar, message) => _sign(library, scalar, message),
        verify: (publicKey, message, signature) =>
            _verify(library, publicKey, message, signature),
        publicKeyOf: (scalar) => _publicKeyOf(library, scalar),
      );
      return answersRight ? library : null;
    } on Object {
      return null;
    }
  }

  /// Whether the library [name] could be used: it opens, has the functions
  /// and answers [knownAnswers] right. [wanted] is not asked.
  @visibleForTesting
  static bool usable(
    String name, {
    P256KnownAnswers knownAnswers = p256KnownAnswers,
  }) => _open(name, knownAnswers) != null;

  /// What a result of `EVP_DigestVerify` says: 1 right, 0 refused,
  /// anything else no answer.
  @visibleForTesting
  static bool? verdictOf(int result) => switch (result) {
    1 => true,
    0 => false,
    _ => null,
  };

  /// Whether the library was found and answered the known answers right.
  static bool get available => _library != null;

  /// The signature (`r || s`, 64 bytes) of [message] by [scalar]. Null
  /// when the library is not [available], [scalar] is not a P-256 private
  /// key, [message] has an element outside 0..255, or the library reports
  /// a failure.
  static Uint8List? sign(List<int> scalar, List<int> message) {
    final library = _library;
    return library == null ? null : _sign(library, scalar, message);
  }

  /// Whether [signature] (`r || s`) is the signature of [message] by
  /// [publicKey] (an uncompressed point). Null when the library is not
  /// [available], the key is not a point of P-256, the signature is not 64
  /// bytes with `r` and `s` from 1 to n - 1, an element is outside 0..255,
  /// or the library reports a failure it tells from a refusal.
  static bool? verify(
    List<int> publicKey,
    List<int> message,
    List<int> signature,
  ) {
    final library = _library;
    return library == null
        ? null
        : _verify(library, publicKey, message, signature);
  }

  /// The uncompressed point of [scalar]; null as [sign] is.
  static Uint8List? publicKeyOf(List<int> scalar) {
    final library = _library;
    return library == null ? null : _publicKeyOf(library, scalar);
  }

  static Uint8List? _sign(
    _Libcrypto library,
    List<int> scalar,
    List<int> message,
  ) {
    final messageBytes = _bytes(message);
    if (!p256IsPrivateKey(scalar) || messageBytes == null) {
      return null;
    }
    final der = p256Sec1(scalar);
    var keyPointer = nullptr.cast<Uint8>();
    var cursor = nullptr.cast<Pointer<Uint8>>();
    var messagePointer = nullptr.cast<Uint8>();
    var signature = nullptr.cast<Uint8>();
    var length = nullptr.cast<Size>();
    var key = nullptr.cast<Void>();
    var context = nullptr.cast<Void>();
    try {
      keyPointer = _native(der);
      cursor = calloc<Pointer<Uint8>>()..value = keyPointer;
      key = library.readPrivate(_ec, nullptr, cursor, der.length);
      if (key == nullptr) {
        return null;
      }
      messagePointer = _native(messageBytes);
      signature = calloc<Uint8>(_maxSignature);
      length = calloc<Size>()..value = _maxSignature;
      context = library.newContext();
      if (context == nullptr ||
          library.signInit(context, nullptr, library.sha256(), nullptr, key) !=
              1 ||
          library.sign(
                context,
                signature,
                length,
                messagePointer,
                messageBytes.length,
              ) !=
              1 ||
          length.value > _maxSignature) {
        return null;
      }
      return p256RawSignature(signature.asTypedList(length.value));
    } finally {
      library
        ..freeContext(context)
        ..freeKey(key)
        ..clearErrors();
      // The private key does not stay in freed memory.
      der.fillRange(0, der.length, 0);
      if (keyPointer != nullptr) {
        keyPointer.asTypedList(der.length).fillRange(0, der.length, 0);
      }
      calloc
        ..free(keyPointer)
        ..free(cursor)
        ..free(messagePointer)
        ..free(signature)
        ..free(length);
    }
  }

  static bool? _verify(
    _Libcrypto library,
    List<int> publicKey,
    List<int> message,
    List<int> signature,
  ) {
    final messageBytes = _bytes(message);
    final signatureBytes = _bytes(signature);
    if (!p256IsPublicKey(publicKey) ||
        messageBytes == null ||
        signatureBytes == null ||
        !p256SignatureInRange(signatureBytes)) {
      return null;
    }
    final spki = p256Spki(publicKey);
    final der = p256DerSignature(signatureBytes);
    var keyPointer = nullptr.cast<Uint8>();
    var cursor = nullptr.cast<Pointer<Uint8>>();
    var messagePointer = nullptr.cast<Uint8>();
    var signaturePointer = nullptr.cast<Uint8>();
    var key = nullptr.cast<Void>();
    var context = nullptr.cast<Void>();
    try {
      keyPointer = _native(spki);
      cursor = calloc<Pointer<Uint8>>()..value = keyPointer;
      key = library.readPublic(nullptr, cursor, spki.length);
      if (key == nullptr) {
        return null;
      }
      messagePointer = _native(messageBytes);
      signaturePointer = _native(der);
      context = library.newContext();
      if (context == nullptr ||
          library.verifyInit(
                context,
                nullptr,
                library.sha256(),
                nullptr,
                key,
              ) !=
              1) {
        return null;
      }
      return verdictOf(
        library.verify(
          context,
          signaturePointer,
          der.length,
          messagePointer,
          messageBytes.length,
        ),
      );
    } finally {
      library
        ..freeContext(context)
        ..freeKey(key)
        ..clearErrors();
      calloc
        ..free(keyPointer)
        ..free(cursor)
        ..free(messagePointer)
        ..free(signaturePointer);
    }
  }

  static Uint8List? _publicKeyOf(_Libcrypto library, List<int> scalar) {
    if (!p256IsPrivateKey(scalar)) {
      return null;
    }
    final der = p256Sec1(scalar);
    var keyPointer = nullptr.cast<Uint8>();
    var cursor = nullptr.cast<Pointer<Uint8>>();
    var out = nullptr.cast<Uint8>();
    var outCursor = nullptr.cast<Pointer<Uint8>>();
    var key = nullptr.cast<Void>();
    try {
      keyPointer = _native(der);
      cursor = calloc<Pointer<Uint8>>()..value = keyPointer;
      key = library.readPrivate(_ec, nullptr, cursor, der.length);
      if (key == nullptr) {
        return null;
      }
      // The length first, then the SubjectPublicKeyInfo into a buffer of
      // that length (OpenSSL moves the cursor past what it writes).
      final length = library.writePublic(key, nullptr);
      if (length != 91) {
        return null;
      }
      out = calloc<Uint8>(length);
      outCursor = calloc<Pointer<Uint8>>()..value = out;
      if (library.writePublic(key, outCursor) != length) {
        return null;
      }
      final spki = Uint8List.fromList(out.asTypedList(length));
      final point = p256PublicKeyFromSpki(spki);
      return _sameBytes(p256Spki(point), spki) ? point : null;
    } on FormatException {
      return null;
    } finally {
      library
        ..freeKey(key)
        ..clearErrors();
      der.fillRange(0, der.length, 0);
      if (keyPointer != nullptr) {
        keyPointer.asTypedList(der.length).fillRange(0, der.length, 0);
      }
      calloc
        ..free(keyPointer)
        ..free(cursor)
        ..free(out)
        ..free(outCursor);
    }
  }

  /// [values] as bytes; null when an element is outside 0..255.
  static Uint8List? _bytes(List<int> values) {
    if (values is Uint8List) {
      return values;
    }
    for (final value in values) {
      if (value < 0 || value > 255) {
        return null;
      }
    }
    return Uint8List.fromList(values);
  }

  /// A copy of [bytes] in native memory, to be freed by the caller; one
  /// byte for no bytes, so that the pointer is never null.
  static Pointer<Uint8> _native(Uint8List bytes) {
    final pointer = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    if (bytes.isNotEmpty) {
      pointer.asTypedList(bytes.length).setAll(0, bytes);
    }
    return pointer;
  }
}

/// Whether [signature] is 64 bytes whose `r` and `s` are each from 1 to
/// n - 1: no signature outside that range is valid, and none is handed to
/// either implementation.
bool p256SignatureInRange(List<int> signature) {
  if (signature.length != 64) {
    return false;
  }
  for (final byte in signature) {
    if (byte < 0 || byte > 255) {
      return false;
    }
  }
  final r = p256Integer(signature.sublist(0, 32));
  final s = p256Integer(signature.sublist(32));
  return r > BigInt.zero && r < p256Order && s > BigInt.zero && s < p256Order;
}

/// Whether an ECDSA P-256 SHA-256 implementation gives the answers of RFC
/// 7515, appendix A.3, and RFC 6979, appendix A.2.5: the public keys of the
/// two private keys, that each published signature verifies, that it does
/// not for another message, by the other key or with one bit changed, and
/// that a signature it makes verifies.
///
/// Asked of `libcrypto` when it is loaded; a library that fails is not
/// used. An implementation that answers null, or throws, fails too.
@visibleForTesting
bool p256KnownAnswers({
  required P256Sign sign,
  required P256Verify verify,
  required P256PublicKeyOf publicKeyOf,
}) {
  try {
    final changed = Uint8List.fromList(_jwsSignature)..[63] ^= 1;
    final own = sign(_rfc6979Scalar, _jwsInput);
    return _same(publicKeyOf(_jwsScalar), _jwsPoint) &&
        _same(publicKeyOf(_rfc6979Scalar), _rfc6979Point) &&
        verify(_jwsPoint, _jwsInput, _jwsSignature) == true &&
        verify(_rfc6979Point, _sample, _rfc6979Signature) == true &&
        // Refused: another message, the other key, one bit changed.
        verify(_jwsPoint, _sample, _jwsSignature) == false &&
        verify(_rfc6979Point, _jwsInput, _jwsSignature) == false &&
        verify(_jwsPoint, _jwsInput, changed) == false &&
        own != null &&
        verify(_rfc6979Point, _jwsInput, own) == true &&
        verify(_jwsPoint, _jwsInput, own) == false;
  } on Object {
    return false;
  }
}

bool _same(Uint8List? answer, List<int> expected) =>
    answer != null && _sameBytes(answer, expected);

bool _sameBytes(List<int> a, List<int> b) {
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

Uint8List _hex(String text) => Uint8List.fromList([
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
]);

/// RFC 7515, A.3: the key `d`, the point `x || y`, the signing input and
/// the signature.
final Uint8List _jwsScalar = _hex(
  '8e9b109e719098bf980487df1f5d77e9cb29606ebed2263b5f57c213df84f4b2',
);
final Uint8List _jwsPoint = _hex(
  '04'
  '7fcdce2770f6c45d4183cbee6fdb4b7b580733357be9ef13bacf6e3c7bd15445'
  'c7f144cd1bbd9b7e872cdfedb9eeb9f4b3695d6ea90b24ad8a4623288588e5ad',
);
final Uint8List _jwsInput = Uint8List.fromList(
  (StringBuffer()
        ..write('eyJhbGciOiJFUzI1NiJ9.')
        ..write(
          'eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFt',
        )
        ..write('cGxlLmNvbS9pc19yb290Ijp0cnVlfQ'))
      .toString()
      .codeUnits,
);
final Uint8List _jwsSignature = _hex(
  '0ed1215379636c483c2f7f155807d402a3b228033af97c7e17819ac3169ea665'
  'c50a07d38c3c70e5d8f12daf084a5480a66590c5f293509a8f3f7f8a83a354d5',
);

/// RFC 6979, A.2.5: the key, its point, and the SHA-256 signature of
/// "sample".
final Uint8List _rfc6979Scalar = _hex(
  'c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721',
);
final Uint8List _rfc6979Point = _hex(
  '04'
  '60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6'
  '7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299',
);
final Uint8List _sample = Uint8List.fromList('sample'.codeUnits);
final Uint8List _rfc6979Signature = _hex(
  'efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716'
  'f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8',
);
