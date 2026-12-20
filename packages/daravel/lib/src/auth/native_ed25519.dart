import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

/// Signs [message] with the Ed25519 key of [seed]; null when it cannot.
typedef Ed25519Sign = Uint8List? Function(List<int> seed, List<int> message);

/// Whether [signature] is the Ed25519 signature of [message] by
/// [publicKey]; null when it cannot say.
typedef Ed25519Verify = bool? Function(
  List<int> publicKey,
  List<int> message,
  List<int> signature,
);

/// The Ed25519 public key of [seed]; null when it cannot derive it.
typedef Ed25519PublicKeyOf = Uint8List? Function(List<int> seed);

/// [ed25519KnownAnswers], or what stands in for it in a test.
typedef Ed25519KnownAnswers = bool Function({
  required Ed25519Sign sign,
  required Ed25519Verify verify,
  required Ed25519PublicKeyOf publicKeyOf,
});

typedef _NewRawKeyNative = Pointer<Void> Function(
  Int,
  Pointer<Void>,
  Pointer<Uint8>,
  Size,
);
typedef _NewRawKey = Pointer<Void> Function(
  int,
  Pointer<Void>,
  Pointer<Uint8>,
  int,
);
typedef _GetRawKeyNative = Int Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Size>,
);
typedef _GetRawKey = int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Size>);
typedef _FreeNative = Void Function(Pointer<Void>);
typedef _Free = void Function(Pointer<Void>);
typedef _NewContextNative = Pointer<Void> Function();
typedef _NewContext = Pointer<Void> Function();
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

/// The functions of `libcrypto` that Ed25519 needs (OpenSSL 3, `EVP_*`).
final class _Libcrypto {
  _Libcrypto(DynamicLibrary library)
    : newRawPrivateKey = library.lookupFunction<_NewRawKeyNative, _NewRawKey>(
        'EVP_PKEY_new_raw_private_key',
      ),
      newRawPublicKey = library.lookupFunction<_NewRawKeyNative, _NewRawKey>(
        'EVP_PKEY_new_raw_public_key',
      ),
      getRawPublicKey = library.lookupFunction<_GetRawKeyNative, _GetRawKey>(
        'EVP_PKEY_get_raw_public_key',
      ),
      freeKey = library.lookupFunction<_FreeNative, _Free>('EVP_PKEY_free'),
      keyFinalizer = NativeFinalizer(
        library.lookup<NativeFunction<_FreeNative>>('EVP_PKEY_free').cast(),
      ),
      newContext = library.lookupFunction<_NewContextNative, _NewContext>(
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

  final _NewRawKey newRawPrivateKey;
  final _NewRawKey newRawPublicKey;
  final _GetRawKey getRawPublicKey;
  final _Free freeKey;

  /// Frees the `EVP_PKEY` of a [NativeEd25519Key] that was not freed
  /// before it was collected.
  final NativeFinalizer keyFinalizer;
  final _NewContext newContext;
  final _Free freeContext;
  final _Init signInit;
  final _Sign sign;
  final _Init verifyInit;
  final _Verify verify;
  final _Clear clearErrors;
}

/// Ed25519 by the system's `libcrypto` (OpenSSL 3, `libcrypto.so.3`), which
/// signs and verifies some twenty times as fast as the Dart implementation
/// and gives the same signatures: Ed25519 is deterministic.
///
/// Linux only, as [NativeCrypt] is, and turned off by the same
/// `DARAVEL_NATIVE_CRYPT=false`. Where the library is missing (a slim
/// container image without `libssl3`), cannot be loaded, lacks a function
/// or fails [ed25519KnownAnswers] when it is loaded, [available] is false
/// and every call answers null: callers then use the Dart implementation.
///
/// [sign], [verify] and [publicKeyOf] build their key from the bytes they
/// are given and free it before they return. A key that signs many
/// messages is built once instead, by [signingKey], and signs with
/// [signWith]: building it derives the public key, which is half the work
/// of a signature. Such a key belongs to the isolate that built it. The
/// error queue OpenSSL keeps per thread is cleared after every call: a
/// refused signature leaves an entry there, and the threads are shared by
/// the isolates.
abstract final class NativeEd25519 {
  static final _Libcrypto? _library = _load();

  /// `EVP_PKEY_ED25519` (`NID_ED25519`).
  static const int _ed25519 = 1087;

  /// Whether the library is to be used at all: on Linux, unless
  /// `DARAVEL_NATIVE_CRYPT` is `false` in [environment].
  @visibleForTesting
  static bool wanted({
    required bool linux,
    required Map<String, String> environment,
  }) => linux && environment['DARAVEL_NATIVE_CRYPT'] != 'false';

  static _Libcrypto? _load() =>
      wanted(linux: Platform.isLinux, environment: Platform.environment)
      ? _open('libcrypto.so.3', ed25519KnownAnswers)
      : null;

  /// The library [name], if it can be opened, has every function Ed25519
  /// needs and answers [knownAnswers] right; null otherwise.
  static _Libcrypto? _open(String name, Ed25519KnownAnswers knownAnswers) {
    try {
      final library = _Libcrypto(DynamicLibrary.open(name));
      final answersRight = knownAnswers(
        sign: (seed, message) => _sign(library, seed, message),
        verify: (publicKey, message, signature) =>
            _verify(library, publicKey, message, signature),
        publicKeyOf: (seed) => _publicKeyOf(library, seed),
      );
      return answersRight ? library : null;
    } on Object {
      return null;
    }
  }

  /// Whether the library [name] could be used: it opens, has the functions
  /// and answers [knownAnswers] right. [wanted] is not asked. For the tests
  /// of what is not used: a name that is not there, a library without the
  /// functions, one whose answers are wrong.
  @visibleForTesting
  static bool usable(
    String name, {
    Ed25519KnownAnswers knownAnswers = ed25519KnownAnswers,
  }) => _open(name, knownAnswers) != null;

  /// What a result of `EVP_DigestVerify` says. 1: the signature is right.
  /// 0: it is not accepted, being wrong or, rarely, because the library
  /// could not check it. Anything else is a failure of another kind and no
  /// answer.
  @visibleForTesting
  static bool? verdictOf(int result) => switch (result) {
    1 => true,
    0 => false,
    _ => null,
  };

  /// Whether the library was found and answered the known answers right.
  static bool get available => _library != null;

  /// The signature (64 bytes) of [message] by the key of [seed]. Null when
  /// the library is not [available], [seed] is not 32 bytes, [seed] or
  /// [message] has an element outside 0..255, or the library reports a
  /// failure. Throws only where native memory cannot be allocated.
  static Uint8List? sign(List<int> seed, List<int> message) {
    final library = _library;
    return library == null ? null : _sign(library, seed, message);
  }

  /// The signing key of [seed], built once to sign many messages with
  /// [signWith]. Null as [sign] is for a seed; the library reads the seed
  /// when the key is built, not later.
  static NativeEd25519Key? signingKey(List<int> seed) {
    final library = _library;
    return library == null ? null : _signingKey(library, seed);
  }

  /// The signature (64 bytes) of [message] by [key]. Null when [key] was
  /// freed, [message] has an element outside 0..255 or the library reports
  /// a failure. Throws only where native memory cannot be allocated.
  static Uint8List? signWith(NativeEd25519Key key, List<int> message) =>
      _signWith(key, message);

  /// Whether [signature] is the signature of [message] by [publicKey].
  /// Null when the library is not [available], [publicKey] is not 32 bytes
  /// or [signature] not 64, any of the three has an element outside
  /// 0..255, or the library reports a failure it tells from a refusal
  /// ([verdictOf]). Throws only where native memory cannot be allocated.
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

  /// The public key (32 bytes) of [seed]; null as [sign] is.
  static Uint8List? publicKeyOf(List<int> seed) {
    final library = _library;
    return library == null ? null : _publicKeyOf(library, seed);
  }

  static Uint8List? _sign(
    _Libcrypto library,
    List<int> seed,
    List<int> message,
  ) {
    final key = _signingKey(library, seed);
    if (key == null) {
      return null;
    }
    try {
      return _signWith(key, message);
    } finally {
      key.free();
    }
  }

  static NativeEd25519Key? _signingKey(_Libcrypto library, List<int> seed) {
    final seedBytes = _bytes(seed);
    if (seedBytes == null || seedBytes.length != 32) {
      return null;
    }
    // Allocated inside the try, so that a failure half-way frees, and
    // zeroes, what was already there.
    var seedPointer = nullptr.cast<Uint8>();
    try {
      seedPointer = _native(seedBytes);
      final key = library.newRawPrivateKey(_ed25519, nullptr, seedPointer, 32);
      return key == nullptr ? null : NativeEd25519Key._(library, key);
    } finally {
      library.clearErrors();
      // The private seed does not stay in freed memory.
      if (seedPointer != nullptr) {
        seedPointer.asTypedList(32).fillRange(0, 32, 0);
      }
      calloc.free(seedPointer);
    }
  }

  static Uint8List? _signWith(NativeEd25519Key key, List<int> message) {
    final library = key._library;
    final pkey = key._key;
    final messageBytes = _bytes(message);
    if (pkey == nullptr || messageBytes == null) {
      return null;
    }
    var messagePointer = nullptr.cast<Uint8>();
    var signature = nullptr.cast<Uint8>();
    var length = nullptr.cast<Size>();
    var context = nullptr.cast<Void>();
    try {
      messagePointer = _native(messageBytes);
      signature = calloc<Uint8>(64);
      length = calloc<Size>()..value = 64;
      context = library.newContext();
      // Ed25519 takes no digest: the message is signed in one call.
      if (context == nullptr ||
          library.signInit(context, nullptr, nullptr, nullptr, pkey) != 1 ||
          library.sign(
                context,
                signature,
                length,
                messagePointer,
                messageBytes.length,
              ) !=
              1 ||
          length.value != 64) {
        return null;
      }
      return Uint8List.fromList(signature.asTypedList(64));
    } finally {
      library
        ..freeContext(context)
        ..clearErrors();
      calloc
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
    final keyBytes = _bytes(publicKey);
    final messageBytes = _bytes(message);
    final signatureBytes = _bytes(signature);
    if (keyBytes == null ||
        keyBytes.length != 32 ||
        messageBytes == null ||
        signatureBytes == null ||
        signatureBytes.length != 64) {
      return null;
    }
    var keyPointer = nullptr.cast<Uint8>();
    var messagePointer = nullptr.cast<Uint8>();
    var signaturePointer = nullptr.cast<Uint8>();
    var key = nullptr.cast<Void>();
    var context = nullptr.cast<Void>();
    try {
      keyPointer = _native(keyBytes);
      messagePointer = _native(messageBytes);
      signaturePointer = _native(signatureBytes);
      key = library.newRawPublicKey(_ed25519, nullptr, keyPointer, 32);
      if (key == nullptr) {
        return null;
      }
      context = library.newContext();
      if (context == nullptr ||
          library.verifyInit(context, nullptr, nullptr, nullptr, key) != 1) {
        return null;
      }
      return verdictOf(
        library.verify(
          context,
          signaturePointer,
          64,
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
        ..free(messagePointer)
        ..free(signaturePointer);
    }
  }

  static Uint8List? _publicKeyOf(_Libcrypto library, List<int> seed) {
    final seedBytes = _bytes(seed);
    if (seedBytes == null || seedBytes.length != 32) {
      return null;
    }
    var seedPointer = nullptr.cast<Uint8>();
    var public = nullptr.cast<Uint8>();
    var length = nullptr.cast<Size>();
    var key = nullptr.cast<Void>();
    try {
      seedPointer = _native(seedBytes);
      public = calloc<Uint8>(32);
      length = calloc<Size>()..value = 32;
      key = library.newRawPrivateKey(_ed25519, nullptr, seedPointer, 32);
      if (key == nullptr ||
          library.getRawPublicKey(key, public, length) != 1 ||
          length.value != 32) {
        return null;
      }
      return Uint8List.fromList(public.asTypedList(32));
    } finally {
      library
        ..freeKey(key)
        ..clearErrors();
      if (seedPointer != nullptr) {
        seedPointer.asTypedList(32).fillRange(0, 32, 0);
      }
      calloc
        ..free(seedPointer)
        ..free(public)
        ..free(length);
    }
  }

  /// [values] as bytes; null when an element is outside 0..255, which the
  /// library would read as its low eight bits.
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

/// An Ed25519 signing key held by `libcrypto`, built by
/// [NativeEd25519.signingKey] from a seed: it signs many messages without
/// deriving its public key again for each ([NativeEd25519.signWith]).
///
/// Its native memory is freed by [free], or when the key is collected
/// (OpenSSL clears the private key as it frees it). A key in use by a call
/// is never freed under it: the key is [Finalizable]. It belongs to the
/// isolate that built it.
final class NativeEd25519Key implements Finalizable {
  NativeEd25519Key._(this._library, this._key) {
    _library.keyFinalizer.attach(this, _key.cast(), detach: this);
  }

  final _Libcrypto _library;
  Pointer<Void> _key;

  /// Whether [free] was called: the key signs no more.
  bool get isFreed => _key == nullptr;

  /// Frees the native key now; later signatures with it answer null. A
  /// second call does nothing.
  void free() {
    final key = _key;
    if (key == nullptr) {
      return;
    }
    _key = nullptr;
    _library.keyFinalizer.detach(this);
    _library.freeKey(key);
  }
}

/// Whether an Ed25519 implementation gives the answers of RFC 8032,
/// section 7.1, tests 1 and 2: the public keys of the two seeds, the two
/// signatures, that each signature verifies, and that it does not verify
/// for the other message, for the other key, or with one bit changed.
///
/// Asked of `libcrypto` when it is loaded; a library that fails is not
/// used. A binding that called every signature valid would let every token
/// in, so the refusals are asked as well as the signatures. An
/// implementation that answers null, or throws, fails too.
@visibleForTesting
bool ed25519KnownAnswers({
  required Ed25519Sign sign,
  required Ed25519Verify verify,
  required Ed25519PublicKeyOf publicKeyOf,
}) {
  const empty = <int>[];
  const oneByte = <int>[0x72];
  try {
    final changed = Uint8List.fromList(_signature1)..[0] ^= 1;
    return _same(publicKeyOf(_seed1), _public1) &&
        _same(publicKeyOf(_seed2), _public2) &&
        _same(sign(_seed1, empty), _signature1) &&
        _same(sign(_seed2, oneByte), _signature2) &&
        verify(_public1, empty, _signature1) == true &&
        verify(_public2, oneByte, _signature2) == true &&
        // Refused: for another message, by another key, one bit changed.
        verify(_public1, oneByte, _signature1) == false &&
        verify(_public2, empty, _signature1) == false &&
        verify(_public1, empty, changed) == false;
  } on Object {
    return false;
  }
}

bool _same(Uint8List? answer, Uint8List expected) {
  if (answer == null || answer.length != expected.length) {
    return false;
  }
  for (var i = 0; i < expected.length; i++) {
    if (answer[i] != expected[i]) {
      return false;
    }
  }
  return true;
}

Uint8List _hex(String text) => Uint8List.fromList([
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
]);

final Uint8List _seed1 = _hex(
  '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
);
final Uint8List _public1 = _hex(
  'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
);
final Uint8List _signature1 = _hex(
  'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
  '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
);
final Uint8List _seed2 = _hex(
  '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
);
final Uint8List _public2 = _hex(
  '3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c',
);
final Uint8List _signature2 = _hex(
  '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
  '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00',
);

/// The y of the two pairs of points of order eight, as encoded.
final List<Uint8List> _orderEight = [
  _hex('26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05'),
  _hex('c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a'),
];

/// Whether [publicKey] is one no Ed25519 key pair has: a point of small
/// order (there are eight), or an encoding that is not canonical (a y of
/// p = 2^255 - 19 or above, or x = 0 with the sign bit set). Anything that
/// is not 32 bytes counts as well.
///
/// An application must never configure such a key. Implementations of
/// Ed25519 are free to differ on such keys, so a verification with one is
/// left to the Dart implementation: what it answered before, it answers
/// still. For every other key `libcrypto` and the Dart implementation
/// answer alike in all that the tests ask.
///
/// The sign bit is not looked at: the y alone tells. Of small order are
/// y = 0, 1, p - 1 and the two y of order eight; p - 1 and all above it
/// are told by one comparison.
bool ed25519KeyIsDegenerate(List<int> publicKey) {
  if (publicKey.length != 32) {
    return true;
  }
  for (final byte in publicKey) {
    if (byte < 0 || byte > 255) {
      return true;
    }
  }
  final last = publicKey[31] & 0x7f;
  // y of p - 1 = ec ff .. ff 7f (little endian) or above.
  var high = last == 0x7f && publicKey[0] >= 0xec;
  // y of 0 or 1.
  var low = last == 0 && publicKey[0] <= 1;
  for (var i = 1; i < 31; i++) {
    high = high && publicKey[i] == 0xff;
    low = low && publicKey[i] == 0;
  }
  if (high || low) {
    return true;
  }
  for (final y in _orderEight) {
    var equal = last == y[31];
    for (var i = 0; i < 31; i++) {
      equal = equal && publicKey[i] == y[i];
    }
    if (equal) {
      return true;
    }
  }
  return false;
}
