import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:meta/meta.dart';

import 'native_cipher.dart';
import 'text_digest.dart';

/// The SHA-256 of [text] in UTF-8, as 64 lower-case hex characters: what
/// `sha256.convert(utf8.encode(text)).toString()` of `package:crypto` gives,
/// for a short text that is hashed on every request (the secret of a token).
/// No branch and no table lookup depends on its letters, but for whether they
/// are ASCII.
String sha256Hex(String text) => HmacSha256._digestHex(text);

/// HMAC-SHA256 (RFC 2104) under one key, for a key that is used for every
/// request. By the system's `libcrypto` where it can be used
/// ([NativeCipher]), in Dart elsewhere: there the hash of the key's two pads
/// is made once and kept, where `Hmac` of `package:crypto` makes it again
/// for every message, half of the work for a short one. The Dart code has no
/// branch and no table lookup that depends on the key or the message.
///
/// It is synchronous and not reentrant, which nothing in one isolate can
/// notice: the message is read before a call returns.
final class HmacSha256 {
  /// The HMAC under [key], a copy of which is kept: see [isFor].
  HmacSha256(List<int> key) : this._(key, inDart: false);

  /// The HMAC under [key] in Dart, also where the library is.
  @visibleForTesting
  HmacSha256.inDart(List<int> key) : this._(key, inDart: true);

  HmacSha256._(List<int> key, {required this._inDart})
    : _key = Uint8List.fromList(key) {
    _innerPad.setAll(
      0,
      key.length > _blockBytes ? sha256.convert(key).bytes : key,
    );
    for (var i = 0; i < _blockBytes; i++) {
      _outerPad[i] = _innerPad[i] ^ 0x5c;
      _innerPad[i] ^= 0x36;
    }
  }

  static const int _blockBytes = 64;

  // Not the library itself: whoever holds this, an `Encrypter`, a key of a
  // token, could then no longer be sent to another isolate. Each isolate
  // asks for its own.
  final bool _inDart;
  final Uint8List _key;
  final Uint8List _innerPad = Uint8List(_blockBytes);
  final Uint8List _outerPad = Uint8List(_blockBytes);
  late final Uint32List _inner = _afterPad(_innerPad);
  late final Uint32List _outer = _afterPad(_outerPad);

  static Uint32List _afterPad(Uint8List pad) {
    final state = Uint32List(8)..setAll(0, _initial);
    _compress(state, pad, 0);
    return state;
  }

  /// Whether this is the HMAC under [key], as its bytes are now: the owner
  /// of a key that is a list may have changed it.
  bool isFor(List<int> key) {
    var difference = key.length ^ _key.length;
    for (var i = 0; difference == 0 && i < _key.length; i++) {
      difference |= key[i] ^ _key[i];
    }
    return difference == 0;
  }

  /// The 32 bytes of the HMAC of [message].
  Uint8List convert(Uint8List message) {
    final result = Uint8List(32);
    _run(message, result);
    return result;
  }

  /// [convert], as 64 lower-case hex characters.
  String hex(Uint8List message) {
    final result = Uint8List(64);
    _run(message, result);
    // Backwards: a byte is read before its place is written.
    for (var i = 63; i >= 0; i--) {
      final digit = (result[i >> 1] >> (4 - 4 * (i & 1))) & 0xf;
      // '0'..'9', 'a'..'f': no lookup by what may be a secret.
      result[i] = 0x30 + digit + (((9 - digit) >> 8) & 0x27);
    }
    return String.fromCharCodes(result);
  }

  /// The digest of SHA-256 itself of [text] ([sha256Hex]).
  static String _digestHex(String text) {
    _state.setAll(0, _initial);
    if (putShortText(text, _words)) {
      _rounds(_state);
    } else {
      _finish(utf8.encode(text), 0);
    }
    return hexOfWords(_state);
  }

  /// Puts the HMAC of [message] into the first 32 bytes of [result].
  void _run(Uint8List message, Uint8List result) {
    if (!_inDart &&
        (NativeCipher.instance?.hmacSha256(
              _innerPad,
              _outerPad,
              message,
              result,
            ) ??
            false)) {
      return;
    }
    _state.setAll(0, _inner);
    _finish(message, _blockBytes);
    final tail = _tail..fillRange(0, 2 * _blockBytes, 0);
    _putState(tail);
    tail[32] = 0x80;
    _putLength(tail, _blockBytes, _blockBytes + 32);
    _state.setAll(0, _outer);
    _compress(_state, tail, 0);
    _putState(result);
  }

  /// Takes [message] into [_state], which has seen [before] bytes already,
  /// and what ends it: the 1 bit and the length in bits.
  static void _finish(Uint8List message, int before) {
    final length = message.length;
    var at = 0;
    for (; at + _blockBytes <= length; at += _blockBytes) {
      _compress(_state, message, at);
    }
    // The rest and the end, in one block or in two.
    final rest = length - at;
    final tail = _tail
      ..fillRange(0, 2 * _blockBytes, 0)
      ..setRange(0, rest, message, at);
    tail[rest] = 0x80;
    final blocks = rest < 56 ? 1 : 2;
    _putLength(tail, blocks * _blockBytes, before + length);
    _compress(_state, tail, 0);
    if (blocks == 2) {
      _compress(_state, tail, _blockBytes);
    }
  }

  static void _putState(Uint8List bytes) {
    for (var i = 0; i < 8; i++) {
      final word = _state[i];
      bytes[4 * i] = word >> 24;
      bytes[4 * i + 1] = word >> 16;
      bytes[4 * i + 2] = word >> 8;
      bytes[4 * i + 3] = word;
    }
  }

  static void _putLength(Uint8List block, int end, int bytes) {
    var bits = bytes * 8;
    for (var i = end - 1; bits > 0; i--) {
      block[i] = bits;
      bits >>= 8;
    }
  }

  static final Uint32List _state = Uint32List(8);
  static final Uint8List _tail = Uint8List(2 * _blockBytes);
  static final Uint32List _words = Uint32List(64);

  static const List<int> _initial = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];

  /// The SHA-256 compression function (FIPS 180-4 §6.2.2) of the block of
  /// [bytes] at [from], into [state].
  static void _compress(Uint32List state, Uint8List bytes, int from) {
    final w = _words;
    for (var i = 0, at = from; i < 16; i++, at += 4) {
      w[i] =
          (bytes[at] << 24) |
          (bytes[at + 1] << 16) |
          (bytes[at + 2] << 8) |
          bytes[at + 3];
    }
    _rounds(state);
  }

  /// [_compress] of the block that is in the first 16 of [_words].
  static void _rounds(Uint32List state) {
    const mask = 0xffffffff;
    final w = _words;
    final k = _constants;
    // A word next to itself, 64 bits: a shift of it holds the rotation in
    // its lower half.
    for (var i = 16; i < 64; i++) {
      final x = w[i - 15];
      final y = w[i - 2];
      final xx = x | (x << 32);
      final yy = y | (y << 32);
      w[i] =
          w[i - 16] +
          w[i - 7] +
          (((xx >>> 7) ^ (xx >>> 18) ^ (x >>> 3)) & mask) +
          (((yy >>> 17) ^ (yy >>> 19) ^ (y >>> 10)) & mask);
    }
    var a = state[0], b = state[1], c = state[2], d = state[3];
    var e = state[4], f = state[5], g = state[6], h = state[7];
    // Eight rounds a turn: each names the variables one place further, so
    // that none has to be moved.
    int t;
    int x;
    for (var i = 0; i < 64; i += 8) {
      x = e | (e << 32);
      t =
          h +
          (((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) & mask) +
          (g ^ (e & (f ^ g))) +
          k[i] +
          w[i];
      d = (d + t) & mask;
      x = a | (a << 32);
      h =
          (t +
              (((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) & mask) +
              ((a & b) | (c & (a | b)))) &
          mask;
      x = d | (d << 32);
      t =
          g +
          (((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) & mask) +
          (f ^ (d & (e ^ f))) +
          k[i + 1] +
          w[i + 1];
      c = (c + t) & mask;
      x = h | (h << 32);
      g =
          (t +
              (((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) & mask) +
              ((h & a) | (b & (h | a)))) &
          mask;
      x = c | (c << 32);
      t =
          f +
          (((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) & mask) +
          (e ^ (c & (d ^ e))) +
          k[i + 2] +
          w[i + 2];
      b = (b + t) & mask;
      x = g | (g << 32);
      f =
          (t +
              (((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) & mask) +
              ((g & h) | (a & (g | h)))) &
          mask;
      x = b | (b << 32);
      t =
          e +
          (((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) & mask) +
          (d ^ (b & (c ^ d))) +
          k[i + 3] +
          w[i + 3];
      a = (a + t) & mask;
      x = f | (f << 32);
      e =
          (t +
              (((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) & mask) +
              ((f & g) | (h & (f | g)))) &
          mask;
      x = a | (a << 32);
      t =
          d +
          (((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) & mask) +
          (c ^ (a & (b ^ c))) +
          k[i + 4] +
          w[i + 4];
      h = (h + t) & mask;
      x = e | (e << 32);
      d =
          (t +
              (((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) & mask) +
              ((e & f) | (g & (e | f)))) &
          mask;
      x = h | (h << 32);
      t =
          c +
          (((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) & mask) +
          (b ^ (h & (a ^ b))) +
          k[i + 5] +
          w[i + 5];
      g = (g + t) & mask;
      x = d | (d << 32);
      c =
          (t +
              (((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) & mask) +
              ((d & e) | (f & (d | e)))) &
          mask;
      x = g | (g << 32);
      t =
          b +
          (((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) & mask) +
          (a ^ (g & (h ^ a))) +
          k[i + 6] +
          w[i + 6];
      f = (f + t) & mask;
      x = c | (c << 32);
      b =
          (t +
              (((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) & mask) +
              ((c & d) | (e & (c | d)))) &
          mask;
      x = f | (f << 32);
      t =
          a +
          (((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) & mask) +
          (h ^ (f & (g ^ h))) +
          k[i + 7] +
          w[i + 7];
      e = (e + t) & mask;
      x = b | (b << 32);
      a =
          (t +
              (((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) & mask) +
              ((b & c) | (d & (b | c)))) &
          mask;
    }
    state[0] += a;
    state[1] += b;
    state[2] += c;
    state[3] += d;
    state[4] += e;
    state[5] += f;
    state[6] += g;
    state[7] += h;
  }

  static final Uint32List _constants = Uint32List.fromList(const [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, //
    0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
    0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
    0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
    0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
    0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ]);
}
