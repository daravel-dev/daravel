import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

typedef _Handle = Pointer<Void>;
typedef _Bytes = Pointer<Uint8>;
typedef _FetchNative = _Handle Function(_Handle, Pointer<Utf8>, _Handle);
typedef _NewContextNative = _Handle Function();
typedef _FreeNative = Void Function(_Handle);
typedef _ResetNative = Int Function(_Handle);
typedef _CipherInitNative = Int Function(
  _Handle,
  _Handle,
  _Handle,
  _Bytes,
  _Bytes,
  Int,
);
typedef _CipherInit = int Function(
  _Handle,
  _Handle,
  _Handle,
  _Bytes,
  _Bytes,
  int,
);
typedef _SetPaddingNative = Int Function(_Handle, Int);
typedef _SetPadding = int Function(_Handle, int);
typedef _ControlNative = Int Function(_Handle, Int, Int, _Bytes);
typedef _Control = int Function(_Handle, int, int, _Bytes);
typedef _CipherUpdateNative = Int Function(
  _Handle,
  _Bytes,
  Pointer<Int>,
  _Bytes,
  Int,
);
typedef _CipherUpdate = int Function(
  _Handle,
  _Bytes,
  Pointer<Int>,
  _Bytes,
  int,
);
typedef _CipherFinalNative = Int Function(_Handle, _Bytes, Pointer<Int>);
typedef _CipherFinal = int Function(_Handle, _Bytes, Pointer<Int>);
typedef _DigestInitNative = Int Function(_Handle, _Handle, _Handle);
typedef _DigestInit = int Function(_Handle, _Handle, _Handle);
typedef _DigestUpdateNative = Int Function(_Handle, _Bytes, Size);
typedef _DigestUpdate = int Function(_Handle, _Bytes, int);
typedef _DigestFinalNative = Int Function(
  _Handle,
  _Bytes,
  Pointer<UnsignedInt>,
);
typedef _DigestFinal = int Function(_Handle, _Bytes, Pointer<UnsignedInt>);
typedef _CleanseNative = Void Function(_Bytes, Size);
typedef _Cleanse = void Function(_Bytes, int);
typedef _ClearErrorsNative = Void Function();
typedef _ClearErrors = void Function();

/// AES-256-CBC, AES-256-GCM and HMAC-SHA256 by the system's `libcrypto`
/// (OpenSSL 3, `libcrypto.so.3`): a cookie is encrypted and signed some six
/// times as fast as in Dart, to the same bytes.
///
/// Linux only, as `NativeEd25519` is, and turned off by the same
/// `DARAVEL_NATIVE_CRYPT=false`. Where the library is missing, cannot be
/// loaded, lacks a function or fails [nativeCipherKnownAnswers] when it is
/// loaded, [instance] is null, and the caller uses its Dart implementation.
///
/// The calls are leaf calls, which hold up the garbage collector of the
/// whole isolate group while they run: none is handed more than
/// [_chunk] bytes, some microseconds of work, however long the message.
///
/// One instance per isolate, with one buffer of native memory: nothing here
/// waits, so no two calls can meet in it. The key is handed over for each
/// call and cleared, with the text, before the call returns: between two
/// calls no key is in native memory.
final class NativeCipher implements Finalizable {
  NativeCipher._(DynamicLibrary library)
    : _cipherInit = library.lookupFunction<_CipherInitNative, _CipherInit>(
        'EVP_CipherInit_ex',
        isLeaf: true,
      ),
      _cipherReset = library
          .lookupFunction<_ResetNative, int Function(_Handle)>(
            'EVP_CIPHER_CTX_reset',
            isLeaf: true,
          ),
      _setPadding = library.lookupFunction<_SetPaddingNative, _SetPadding>(
        'EVP_CIPHER_CTX_set_padding',
        isLeaf: true,
      ),
      _control = library.lookupFunction<_ControlNative, _Control>(
        'EVP_CIPHER_CTX_ctrl',
        isLeaf: true,
      ),
      _cipherUpdate = library
          .lookupFunction<_CipherUpdateNative, _CipherUpdate>(
            'EVP_CipherUpdate',
            isLeaf: true,
          ),
      _cipherFinal = library.lookupFunction<_CipherFinalNative, _CipherFinal>(
        'EVP_CipherFinal_ex',
        isLeaf: true,
      ),
      _digestInit = library.lookupFunction<_DigestInitNative, _DigestInit>(
        'EVP_DigestInit_ex',
        isLeaf: true,
      ),
      _digestUpdate = library
          .lookupFunction<_DigestUpdateNative, _DigestUpdate>(
            'EVP_DigestUpdate',
            isLeaf: true,
          ),
      _digestFinal = library.lookupFunction<_DigestFinalNative, _DigestFinal>(
        'EVP_DigestFinal_ex',
        isLeaf: true,
      ),
      _cleanse = library.lookupFunction<_CleanseNative, _Cleanse>(
        'OPENSSL_cleanse',
        isLeaf: true,
      ),
      _clearErrors = library.lookupFunction<_ClearErrorsNative, _ClearErrors>(
        'ERR_clear_error',
      ) {
    // Each is freed when this object is collected or its isolate ends.
    _Handle owned(_Handle handle, String free) {
      if (handle == nullptr) {
        throw StateError('libcrypto gave nothing to be freed by $free.');
      }
      final finalizer = _finalizers[free] ??= NativeFinalizer(
        library.lookup<NativeFunction<_FreeNative>>(free),
      );
      finalizer.attach(this, handle);
      return handle;
    }

    _Handle fetched(String kind, String name) => using(
      (arena) => owned(
        library.lookupFunction<_FetchNative, _FetchNative>('${kind}_fetch')(
          nullptr,
          name.toNativeUtf8(allocator: arena),
          nullptr,
        ),
        '${kind}_free',
      ),
    );

    _Handle context(String kind) => owned(
      library.lookupFunction<_NewContextNative, _NewContextNative>(
        '${kind}_new',
      )(),
      '${kind}_free',
    );

    _cbc = fetched('EVP_CIPHER', 'AES-256-CBC');
    _gcm = fetched('EVP_CIPHER', 'AES-256-GCM');
    _sha256 = fetched('EVP_MD', 'SHA256');
    _cipher = context('EVP_CIPHER_CTX');
    _digest = context('EVP_MD_CTX');
    _memory = calloc<Uint8>(_size);
    _memoryFinalizer.attach(this, _memory.cast());
    _view = _memory.asTypedList(_size);
  }

  static final NativeFinalizer _memoryFinalizer = NativeFinalizer(
    calloc.nativeFree,
  );

  /// The library of this isolate, null where it is not to be used.
  static final NativeCipher? instance =
      wanted(linux: Platform.isLinux, environment: Platform.environment)
      ? open('libcrypto.so.3')
      : null;

  /// Whether the library is to be used at all: on Linux, unless
  /// `DARAVEL_NATIVE_CRYPT` is `false` in [environment].
  @visibleForTesting
  static bool wanted({
    required bool linux,
    required Map<String, String> environment,
  }) => linux && environment['DARAVEL_NATIVE_CRYPT'] != 'false';

  /// The library [name], if it can be opened, has every function and
  /// answers [knownAnswers] right; null otherwise. [wanted] is not asked.
  @visibleForTesting
  static NativeCipher? open(
    String name, {
    bool Function(NativeCipher library) knownAnswers = nativeCipherKnownAnswers,
  }) {
    try {
      final library = NativeCipher._(DynamicLibrary.open(name));
      return knownAnswers(library) ? library : null;
    } on Object {
      return null;
    }
  }

  // The finalizers of this library's objects, by the function that frees.
  final Map<String, NativeFinalizer> _finalizers = {};
  final _CipherInit _cipherInit;
  final int Function(_Handle) _cipherReset;
  final _SetPadding _setPadding;
  final _Control _control;
  final _CipherUpdate _cipherUpdate;
  final _CipherFinal _cipherFinal;
  final _DigestInit _digestInit;
  final _DigestUpdate _digestUpdate;
  final _DigestFinal _digestFinal;
  final _Cleanse _cleanse;
  final _ClearErrors _clearErrors;
  late final _Handle _cbc;
  late final _Handle _gcm;
  late final _Handle _sha256;
  late final _Handle _cipher;
  late final _Handle _digest;

  /// The key or a pad (64 bytes), the initialisation vector, the tag, a
  /// length, and from [_data] on the text, [_chunk] bytes at a time.
  late final _Bytes _memory;
  late final Uint8List _view;
  static const int _iv = 64;
  static const int _tag = 80;
  static const int _length = 96;
  static const int _data = 128;
  static const int _chunk = 8192;
  static const int _size = _data + _chunk;

  // EVP_CTRL_AEAD_GET_TAG and EVP_CTRL_AEAD_SET_TAG.
  static const int _getTag = 0x10;
  static const int _setTag = 0x11;

  /// [blocks], whole blocks of 16 bytes, encrypted in CBC mode under the 32
  /// bytes of [key] from the 16 of [iv], or decrypted when not [encrypt].
  /// No padding is added or looked at. Null when the library fails.
  Uint8List? cbc(
    List<int> key,
    Uint8List iv,
    Uint8List blocks, {
    required bool encrypt,
  }) {
    _checkLengths(key, iv, 16);
    if (blocks.length % 16 != 0) {
      throw ArgumentError.value(blocks.length, 'blocks', 'must be whole');
    }
    final out = Uint8List(blocks.length);
    var right = false;
    try {
      right =
          _start(_cbc, key, iv, encrypt: encrypt) &&
          _setPadding(_cipher, 0) == 1 &&
          _through(blocks, out) &&
          _cipherFinal(_cipher, _memory + _data, (_memory + _length).cast()) ==
              1;
    } finally {
      _finish(blocks.length, right: right);
    }
    return right ? out : null;
  }

  /// [clear] encrypted in GCM mode under the 32 bytes of [key] and the 12 of
  /// [iv], and its tag of 16 bytes. Null when the library fails.
  ({Uint8List cipherText, Uint8List tag})? gcmEncrypt(
    List<int> key,
    Uint8List iv,
    Uint8List clear,
  ) {
    _checkLengths(key, iv, 12);
    final out = Uint8List(clear.length);
    final tag = Uint8List(16);
    var right = false;
    try {
      right =
          _start(_gcm, key, iv, encrypt: true) &&
          _through(clear, out) &&
          _cipherFinal(_cipher, _memory + _data, (_memory + _length).cast()) ==
              1 &&
          _control(_cipher, _getTag, 16, _memory + _tag) == 1;
      if (right) {
        tag.setRange(0, 16, _view, _tag);
      }
    } finally {
      _finish(clear.length, right: right);
    }
    return right ? (cipherText: out, tag: tag) : null;
  }

  /// Decrypts [cipherText] into [clear], as long as it is. True when the 16
  /// bytes of [tag] are right. False when they are not, and [clear] is
  /// zeroes again: a text is never given with a wrong tag. Null when the
  /// library failed before it could tell.
  bool? gcmDecrypt(
    List<int> key,
    Uint8List iv,
    Uint8List cipherText,
    Uint8List tag,
    Uint8List clear,
  ) {
    _checkLengths(key, iv, 12);
    // The library takes a shorter tag for a truncated one, which is easier
    // to guess.
    if (tag.length != 16) {
      throw ArgumentError.value(tag.length, 'tag', 'must be 16 bytes');
    }
    var right = false;
    try {
      if (!_start(_gcm, key, iv, encrypt: false)) {
        return null;
      }
      _view.setRange(_tag, _tag + 16, tag);
      if (_control(_cipher, _setTag, 16, _memory + _tag) != 1 ||
          !_through(cipherText, clear)) {
        return null;
      }
      return right =
          _cipherFinal(_cipher, _memory + _data, (_memory + _length).cast()) ==
          1;
    } finally {
      if (!right) {
        clear.fillRange(0, clear.length, 0);
      }
      _finish(cipherText.length, right: right);
    }
  }

  /// HMAC-SHA256 (RFC 2104) of [message] into the first 32 bytes of
  /// [result], under the key whose two pads, 64 bytes each, are [inner] and
  /// [outer]. False when the library fails, and [result] says nothing.
  bool hmacSha256(
    Uint8List inner,
    Uint8List outer,
    Uint8List message,
    Uint8List result,
  ) {
    var right = false;
    try {
      _view.setRange(0, 64, inner);
      if (_digestInit(_digest, _sha256, nullptr) != 1 ||
          _digestUpdate(_digest, _memory, 64) != 1) {
        return false;
      }
      for (var at = 0; at < message.length; at += _chunk) {
        final length = min(_chunk, message.length - at);
        _view.setRange(_data, _data + length, message, at);
        if (_digestUpdate(_digest, _memory + _data, length) != 1) {
          return false;
        }
      }
      if (_digestFinal(_digest, _memory + _iv, nullptr) != 1) {
        return false;
      }
      _view.setRange(0, 64, outer);
      // The pad and, right behind it, the inner hash.
      right =
          _digestInit(_digest, _sha256, nullptr) == 1 &&
          _digestUpdate(_digest, _memory, 64 + 32) == 1 &&
          _digestFinal(_digest, _memory + _iv, nullptr) == 1;
      if (right) {
        result.setRange(0, 32, _view, _iv);
      }
      return right;
    } finally {
      _cleanse(_memory, _data + min(_chunk, message.length));
      if (!right) {
        _clearErrors();
      }
    }
  }

  static void _checkLengths(List<int> key, Uint8List iv, int ivLength) {
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key', 'must be 32 bytes');
    }
    if (iv.length != ivLength) {
      throw ArgumentError.value(iv.length, 'iv', 'must be $ivLength bytes');
    }
  }

  bool _start(
    _Handle cipher,
    List<int> key,
    Uint8List iv, {
    required bool encrypt,
  }) {
    _view
      ..setRange(0, 32, key)
      ..setRange(_iv, _iv + iv.length, iv);
    return _cipherInit(
          _cipher,
          cipher,
          nullptr,
          _memory,
          _memory + _iv,
          encrypt ? 1 : 0,
        ) ==
        1;
  }

  /// Puts [from] through the cipher into [to]. A chunk is whole blocks, so
  /// each comes out as long as it went in.
  bool _through(Uint8List from, Uint8List to) {
    final data = _memory + _data;
    final written = (_memory + _length).cast<Int>();
    for (var at = 0; at < from.length; at += _chunk) {
      final length = min(_chunk, from.length - at);
      _view.setRange(_data, _data + length, from, at);
      if (_cipherUpdate(_cipher, data, written, data, length) != 1 ||
          written.value != length) {
        return false;
      }
      to.setRange(at, at + length, _view, _data);
    }
    return true;
  }

  /// Clears the key, the schedule made of it and the text.
  void _finish(int length, {required bool right}) {
    _cipherReset(_cipher);
    _cleanse(_memory, _data + min(_chunk, length));
    if (!right) {
      // A refusal leaves an entry in the queue of a thread the isolates
      // share.
      _clearErrors();
    }
  }
}

/// Whether [library] gives the published answers: AES-256-CBC of NIST SP
/// 800-38A (F.2.5 and F.2.6), AES-256-GCM of the GCM specification (test
/// case 14), whose tag with one bit changed it must refuse, and HMAC-SHA256
/// of RFC 4231 (test case 2). Asked when it is loaded; a library that fails
/// is not used.
@visibleForTesting
bool nativeCipherKnownAnswers(NativeCipher library) {
  final key = _hex(
    '603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4',
  );
  final iv = _hex('000102030405060708090a0b0c0d0e0f');
  final clear = _hex(
    '6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51',
  );
  final encrypted = _hex(
    'f58c4c04d6e5f1ba779eabfb5f7bfbd69cfc4e967edb808d679f777bc6702c7d',
  );
  final zeroes = Uint8List(32);
  final block = Uint8List(16);
  final sealed = library.gcmEncrypt(zeroes, Uint8List(12), block);
  final tag = _hex('d0d1c8a799996bf0265b98b5d48ab919');
  if (sealed == null ||
      !_same(sealed.cipherText, _hex('cea7403d4d606b6e074ec5d3baf39d18')) ||
      !_same(sealed.tag, tag)) {
    return false;
  }
  bool? opened(Uint8List tag) => library.gcmDecrypt(
    zeroes,
    Uint8List(12),
    sealed.cipherText,
    tag,
    block..fillRange(0, 16, 1),
  );
  final inner = Uint8List(64)..fillRange(0, 64, 0x36);
  final outer = Uint8List(64)..fillRange(0, 64, 0x5c);
  const jefe = 'Jefe';
  for (var i = 0; i < jefe.length; i++) {
    inner[i] ^= jefe.codeUnitAt(i);
    outer[i] ^= jefe.codeUnitAt(i);
  }
  final mac = Uint8List(32);
  return _same(library.cbc(key, iv, clear, encrypt: true), encrypted) &&
      _same(library.cbc(key, iv, encrypted, encrypt: false), clear) &&
      opened(tag) == true &&
      _same(block, Uint8List(16)) &&
      opened(Uint8List.fromList(tag)..[15] ^= 1) == false &&
      library.hmacSha256(
        inner,
        outer,
        Uint8List.fromList('what do ya want for nothing?'.codeUnits),
        mac,
      ) &&
      _same(
        mac,
        _hex(
          '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843',
        ),
      );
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
