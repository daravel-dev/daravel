import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

final Random _system = Random.secure();

/// [length] bytes of the system's secure random source, for a key, an
/// initialisation vector or a token. On Linux by one `getrandom` for all of
/// them ([KernelRandom]); elsewhere by `Random.secure()`, which asks the
/// system once per number it gives, whatever the number's size: it is asked
/// for four bytes at a time, not for one.
Uint8List secureRandomBytes(int length) {
  final bytes = Uint8List(length);
  if (!(KernelRandom.instance?.fill(bytes) ?? false)) {
    fillFromRandomSecure(bytes);
  }
  return bytes;
}

/// Fills [bytes] by `Random.secure()`.
@visibleForTesting
void fillFromRandomSecure(Uint8List bytes) {
  final length = bytes.length;
  var i = 0;
  for (; i + 4 <= length; i += 4) {
    final word = _system.nextInt(1 << 32);
    bytes[i] = word;
    bytes[i + 1] = word >> 8;
    bytes[i + 2] = word >> 16;
    bytes[i + 3] = word >> 24;
  }
  for (; i < length; i++) {
    bytes[i] = _system.nextInt(256);
  }
}

typedef _GetRandomNative = IntPtr Function(Pointer<Uint8>, Size, UnsignedInt);

/// `getrandom` as [KernelRandom] calls it: how many bytes it wrote.
typedef GetRandom = int Function(Pointer<Uint8> buffer, int length, int flags);

/// The kernel's random source, which `Random.secure()` reads too, asked
/// directly: `getrandom` of the C library, up to 256 bytes a call, which
/// the kernel gives whole or not at all.
final class KernelRandom implements Finalizable {
  /// Asks [_getRandom].
  @visibleForTesting
  KernelRandom(this._getRandom) {
    _memoryFinalizer.attach(this, _memory.cast());
  }

  static final NativeFinalizer _memoryFinalizer = NativeFinalizer(
    calloc.nativeFree,
  );

  /// The source of this isolate; null on other systems than Linux, with a C
  /// library that has no `getrandom`, and with `DARAVEL_NATIVE_CRYPT=false`.
  static final KernelRandom? instance = _load();

  static KernelRandom? _load() {
    if (!Platform.isLinux ||
        Platform.environment['DARAVEL_NATIVE_CRYPT'] == 'false') {
      return null;
    }
    try {
      return KernelRandom(
        DynamicLibrary.process().lookupFunction<_GetRandomNative, GetRandom>(
          'getrandom',
          isLeaf: true,
        ),
      );
    } on ArgumentError {
      return null;
    }
  }

  static const int _most = 256;

  final GetRandom _getRandom;
  final Pointer<Uint8> _memory = calloc<Uint8>(_most);
  late final Uint8List _view = _memory.asTypedList(_most);

  /// Fills [bytes]. False when the kernel did not give all that was asked:
  /// [bytes] are then not to be used.
  bool fill(Uint8List bytes) {
    for (var at = 0; at < bytes.length; at += _most) {
      final length = min(_most, bytes.length - at);
      if (_getRandom(_memory, length, 0) != length) {
        return false;
      }
      bytes.setRange(at, at + length, _view);
      _view.fillRange(0, length, 0);
    }
    return true;
  }
}

/// Unpredictable identifiers without a system call for each (a request's
/// id, its span's): ChaCha20 (RFC 8439) under a key from the system's
/// secure random source, with a new key from its own output at every refill
/// (fast key erasure, how Linux serves `getrandom` itself), so what it gave
/// before cannot be computed from what it holds. The system gives a fresh
/// key every [_refillsPerSeed] refills.
///
/// For what names something, never for what proves something: a session id,
/// a token, a key or a nonce of a cipher comes from [secureRandomBytes] or
/// `Random.secure()`.
final class IdRandom {
  /// A generator whose keys come from [_source].
  @visibleForTesting
  IdRandom.from(this._source);

  /// The generator of this isolate: each isolate seeds its own.
  static final IdRandom instance = IdRandom.from(_system);

  static const int _blocks = 4;
  static const int _refillsPerSeed = 1 << 14;

  final Random _source;
  final Uint32List _key = Uint32List(8);
  final Uint32List _output = Uint32List(16 * _blocks);
  final Uint32List _block = Uint32List(16);
  int _next = 16 * _blocks;
  int _refills = 0;

  /// The next 32 bits.
  int nextWord() {
    if (_next == _output.length) {
      _refill();
    }
    final word = _output[_next];
    // Given once: what is left behind tells nothing of it.
    _output[_next++] = 0;
    return word;
  }

  /// [words] times eight lower-case hex characters.
  String hex(int words) {
    final length = words * 8;
    if (length > _text.length) {
      _text = Uint8List(length);
      _digits = ByteData.sublistView(_text);
    }
    for (var at = 0; at < length; at += 8) {
      _digits.setUint64(at, _digitsOf(nextWord()), Endian.little);
    }
    return String.fromCharCodes(_text, 0, length);
  }

  /// Where [hex] writes the digits, over those of the id before.
  Uint8List _text = Uint8List(24);
  late ByteData _digits = ByteData.sublistView(_text);

  /// The eight hex digits of [word], a byte each, all at once and the first of
  /// them in the lowest: its halves change places and move apart, then their
  /// bytes, then the digits of these. Each becomes the character of a figure,
  /// and one above 9 a letter, 39 further on.
  static int _digitsOf(int word) {
    var digits = word >> 16 | (word & 0xffff) << 32;
    digits =
        digits >> 8 & 0x000000ff000000ff | (digits & 0x000000ff000000ff) << 16;
    digits =
        digits >> 4 & 0x000f000f000f000f | (digits & 0x000f000f000f000f) << 8;
    // A carry into the upper half of the byte from 10 on.
    final letters = (digits + 0x0606060606060606) >> 4 & 0x0101010101010101;
    return digits + 0x3030303030303030 + letters * 39;
  }

  void _refill() {
    if (_refills % _refillsPerSeed == 0) {
      // Whole or not at all: a source that fails must not leave a key that
      // anyone knows, nor count as asked.
      final key = [for (var i = 0; i < 8; i++) _source.nextInt(1 << 32)];
      _key.setAll(0, key);
    }
    _refills++;
    for (var i = 0; i < _blocks; i++) {
      chaCha20Block(_key, i, 0, 0, 0, _block);
      _output.setRange(16 * i, 16 * (i + 1), _block);
    }
    _block.fillRange(0, _block.length, 0);
    _key.setRange(0, 8, _output);
    _output.fillRange(0, 8, 0);
    _next = 8;
  }
}

/// The ChaCha20 block function (RFC 8439 §2.3) of [key], the block [counter]
/// and the nonce [n0] [n1] [n2], as sixteen words into [out].
void chaCha20Block(
  Uint32List key,
  int counter,
  int n0,
  int n1,
  int n2,
  Uint32List out,
) {
  const mask = 0xffffffff;
  const c0 = 0x61707865, c1 = 0x3320646e, c2 = 0x79622d32, c3 = 0x6b206574;
  var x0 = c0, x1 = c1, x2 = c2, x3 = c3;
  var x4 = key[0], x5 = key[1], x6 = key[2], x7 = key[3];
  var x8 = key[4], x9 = key[5], x10 = key[6], x11 = key[7];
  var x12 = counter, x13 = n0, x14 = n1, x15 = n2;
  for (var round = 0; round < 10; round++) {
    // The columns.
    x0 = (x0 + x4) & mask;
    x12 ^= x0;
    x12 = ((x12 << 16) | (x12 >> 16)) & mask;
    x8 = (x8 + x12) & mask;
    x4 ^= x8;
    x4 = ((x4 << 12) | (x4 >> 20)) & mask;
    x0 = (x0 + x4) & mask;
    x12 ^= x0;
    x12 = ((x12 << 8) | (x12 >> 24)) & mask;
    x8 = (x8 + x12) & mask;
    x4 ^= x8;
    x4 = ((x4 << 7) | (x4 >> 25)) & mask;

    x1 = (x1 + x5) & mask;
    x13 ^= x1;
    x13 = ((x13 << 16) | (x13 >> 16)) & mask;
    x9 = (x9 + x13) & mask;
    x5 ^= x9;
    x5 = ((x5 << 12) | (x5 >> 20)) & mask;
    x1 = (x1 + x5) & mask;
    x13 ^= x1;
    x13 = ((x13 << 8) | (x13 >> 24)) & mask;
    x9 = (x9 + x13) & mask;
    x5 ^= x9;
    x5 = ((x5 << 7) | (x5 >> 25)) & mask;

    x2 = (x2 + x6) & mask;
    x14 ^= x2;
    x14 = ((x14 << 16) | (x14 >> 16)) & mask;
    x10 = (x10 + x14) & mask;
    x6 ^= x10;
    x6 = ((x6 << 12) | (x6 >> 20)) & mask;
    x2 = (x2 + x6) & mask;
    x14 ^= x2;
    x14 = ((x14 << 8) | (x14 >> 24)) & mask;
    x10 = (x10 + x14) & mask;
    x6 ^= x10;
    x6 = ((x6 << 7) | (x6 >> 25)) & mask;

    x3 = (x3 + x7) & mask;
    x15 ^= x3;
    x15 = ((x15 << 16) | (x15 >> 16)) & mask;
    x11 = (x11 + x15) & mask;
    x7 ^= x11;
    x7 = ((x7 << 12) | (x7 >> 20)) & mask;
    x3 = (x3 + x7) & mask;
    x15 ^= x3;
    x15 = ((x15 << 8) | (x15 >> 24)) & mask;
    x11 = (x11 + x15) & mask;
    x7 ^= x11;
    x7 = ((x7 << 7) | (x7 >> 25)) & mask;

    // The diagonals.
    x0 = (x0 + x5) & mask;
    x15 ^= x0;
    x15 = ((x15 << 16) | (x15 >> 16)) & mask;
    x10 = (x10 + x15) & mask;
    x5 ^= x10;
    x5 = ((x5 << 12) | (x5 >> 20)) & mask;
    x0 = (x0 + x5) & mask;
    x15 ^= x0;
    x15 = ((x15 << 8) | (x15 >> 24)) & mask;
    x10 = (x10 + x15) & mask;
    x5 ^= x10;
    x5 = ((x5 << 7) | (x5 >> 25)) & mask;

    x1 = (x1 + x6) & mask;
    x12 ^= x1;
    x12 = ((x12 << 16) | (x12 >> 16)) & mask;
    x11 = (x11 + x12) & mask;
    x6 ^= x11;
    x6 = ((x6 << 12) | (x6 >> 20)) & mask;
    x1 = (x1 + x6) & mask;
    x12 ^= x1;
    x12 = ((x12 << 8) | (x12 >> 24)) & mask;
    x11 = (x11 + x12) & mask;
    x6 ^= x11;
    x6 = ((x6 << 7) | (x6 >> 25)) & mask;

    x2 = (x2 + x7) & mask;
    x13 ^= x2;
    x13 = ((x13 << 16) | (x13 >> 16)) & mask;
    x8 = (x8 + x13) & mask;
    x7 ^= x8;
    x7 = ((x7 << 12) | (x7 >> 20)) & mask;
    x2 = (x2 + x7) & mask;
    x13 ^= x2;
    x13 = ((x13 << 8) | (x13 >> 24)) & mask;
    x8 = (x8 + x13) & mask;
    x7 ^= x8;
    x7 = ((x7 << 7) | (x7 >> 25)) & mask;

    x3 = (x3 + x4) & mask;
    x14 ^= x3;
    x14 = ((x14 << 16) | (x14 >> 16)) & mask;
    x9 = (x9 + x14) & mask;
    x4 ^= x9;
    x4 = ((x4 << 12) | (x4 >> 20)) & mask;
    x3 = (x3 + x4) & mask;
    x14 ^= x3;
    x14 = ((x14 << 8) | (x14 >> 24)) & mask;
    x9 = (x9 + x14) & mask;
    x4 ^= x9;
    x4 = ((x4 << 7) | (x4 >> 25)) & mask;
  }
  out[0] = x0 + c0;
  out[1] = x1 + c1;
  out[2] = x2 + c2;
  out[3] = x3 + c3;
  out[4] = x4 + key[0];
  out[5] = x5 + key[1];
  out[6] = x6 + key[2];
  out[7] = x7 + key[3];
  out[8] = x8 + key[4];
  out[9] = x9 + key[5];
  out[10] = x10 + key[6];
  out[11] = x11 + key[7];
  out[12] = x12 + counter;
  out[13] = x13 + n0;
  out[14] = x14 + n1;
  out[15] = x15 + n2;
}
