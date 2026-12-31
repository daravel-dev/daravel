import 'dart:convert' show utf8;
import 'dart:typed_data';

/// The SHA-1 of [text] in UTF-8, as 40 lower-case hex characters: what
/// `sha1.convert(utf8.encode(text)).toString()` of `package:crypto` gives, for
/// a short text that is hashed on every request (what a rate limit counts by).
///
/// It is synchronous and not reentrant, which nothing in one isolate can
/// notice.
String sha1Hex(String text) {
  _state
    ..[0] = 0x67452301
    ..[1] = 0xefcdab89
    ..[2] = 0x98badcfe
    ..[3] = 0x10325476
    ..[4] = 0xc3d2e1f0;
  if (_putShortText(text, _words)) {
    _rounds();
  } else {
    _hashLong(utf8.encode(text), _words, _rounds);
  }
  return _hexOfWords(_state);
}

/// The SHA-256 of [text] in UTF-8, as 64 lower-case hex characters: what
/// `sha256.convert(utf8.encode(text)).toString()` of `package:crypto` gives,
/// for a short text that is hashed on every request (the secret of a token).
/// No branch and no table lookup depends on its letters, but for whether they
/// are ASCII.
String sha256Hex(String text) {
  _state256.setAll(0, _initial256);
  if (_putShortText(text, _words256)) {
    _rounds256();
  } else {
    _hashLong(utf8.encode(text), _words256, _rounds256);
  }
  return _hexOfWords(_state256);
}

/// Puts [text] with what ends a message, the 1 bit and the length in bits, into
/// the first 16 of [words]: the one block that SHA-1 and SHA-256 make of it.
/// False, with nothing said about the words, for a text that is not ASCII or
/// takes more than a block.
bool _putShortText(String text, Uint32List words) {
  final length = text.length;
  if (length > _blockBytes - 9) {
    return false;
  }
  var word = 0;
  for (var i = 0; i < length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0x80) {
      return false;
    }
    word = (word << 8) | unit;
    if (i & 3 == 3) {
      words[i >> 2] = word;
      word = 0;
    }
  }
  final last = length >> 2;
  words[last] = ((word << 8) | 0x80) << (24 - 8 * (length & 3));
  for (var i = last + 1; i < 15; i++) {
    words[i] = 0;
  }
  words[15] = length * 8;
  return true;
}

/// The 32-bit [words] one after another in lower-case hex, the high digit of
/// each first. No branch and no table lookup depends on them.
String _hexOfWords(Uint32List words) {
  final hex = Uint8List(words.length * 8);
  var at = 0;
  for (var i = 0; i < words.length; i++) {
    final word = words[i];
    for (var half = word >>> 16; ; half = word & 0xffff) {
      // Four digits, a byte for each.
      var digits = (half | (half << 8)) & 0x00ff00ff;
      digits = (digits | (digits << 4)) & 0x0f0f0f0f;
      // '0'..'9', and 0x27 further on 'a'..'f'.
      digits +=
          0x30303030 + (((digits + 0x06060606) >>> 4) & 0x01010101) * 0x27;
      hex[at] = digits >>> 24;
      hex[at + 1] = digits >>> 16;
      hex[at + 2] = digits >>> 8;
      hex[at + 3] = digits;
      at += 4;
      if (at & 7 == 0) {
        break;
      }
    }
  }
  return String.fromCharCodes(hex);
}

/// Hashes [message] block by block: each goes into the first 16 of [words], and
/// [rounds] take it from there.
void _hashLong(Uint8List message, Uint32List words, void Function() rounds) {
  final length = message.length;
  var at = 0;
  for (; at + _blockBytes <= length; at += _blockBytes) {
    _putBlock(message, at, words);
    rounds();
  }
  // The rest, the 1 bit and the length in bits: in one block, or in two.
  final rest = length - at;
  final tail = _tail
    ..fillRange(0, 2 * _blockBytes, 0)
    ..setRange(0, rest, message, at);
  tail[rest] = 0x80;
  final end = rest < 56 ? _blockBytes : 2 * _blockBytes;
  var bits = length * 8;
  for (var i = end - 1; bits > 0; i--) {
    tail[i] = bits;
    bits >>= 8;
  }
  _putBlock(tail, 0, words);
  rounds();
  if (end > _blockBytes) {
    _putBlock(tail, _blockBytes, words);
    rounds();
  }
}

const int _blockBytes = 64;

final Uint32List _state = Uint32List(5);
final Uint8List _tail = Uint8List(2 * _blockBytes);
final Uint32List _words = Uint32List(80);

/// The [_words] in pairs, on the little-endian machines that Dart runs on.
final Uint64List _pairs = _words.buffer.asUint64List();

/// Puts the block of [bytes] at [from] into the first 16 of [w], the high byte
/// of each word first.
void _putBlock(Uint8List bytes, int from, Uint32List w) {
  for (var i = 0, at = from; i < 16; i++, at += 4) {
    w[i] =
        (bytes[at] << 24) |
        (bytes[at + 1] << 16) |
        (bytes[at + 2] << 8) |
        bytes[at + 3];
  }
}

/// The SHA-1 compression function (FIPS 180-4 §6.1.2) of the block that is in
/// the first 16 of [_words], into [_state].
void _rounds() {
  const mask = 0xffffffff;
  // Two words at once, the lower half of each pair the first of them: a word
  // is made of the one three in front of it, never of its neighbour.
  const lower = 0x0000000100000001;
  final p = _pairs;
  var last = p[7];
  for (var i = 8, before = p[6]; i < 40; i++) {
    final x = ((before >>> 32) | (last << 32)) ^ p[i - 4] ^ p[i - 7] ^ p[i - 8];
    before = last;
    last = ((x << 1) & ~lower) | ((x >>> 31) & lower);
    p[i] = last;
  }
  final w = _words;
  final state = _state;
  var a = state[0], b = state[1], c = state[2], d = state[3], e = state[4];
  // Five rounds a turn: each names the variables one place further, so that
  // none has to be moved.
  for (var i = 0; i < 20; i += 5) {
    e += ((a << 5) | (a >>> 27)) + (d ^ (b & (c ^ d))) + 0x5a827999 + w[i];
    e &= mask;
    b = ((b << 30) | (b >>> 2)) & mask;
    d += ((e << 5) | (e >>> 27)) + (c ^ (a & (b ^ c))) + 0x5a827999 + w[i + 1];
    d &= mask;
    a = ((a << 30) | (a >>> 2)) & mask;
    c += ((d << 5) | (d >>> 27)) + (b ^ (e & (a ^ b))) + 0x5a827999 + w[i + 2];
    c &= mask;
    e = ((e << 30) | (e >>> 2)) & mask;
    b += ((c << 5) | (c >>> 27)) + (a ^ (d & (e ^ a))) + 0x5a827999 + w[i + 3];
    b &= mask;
    d = ((d << 30) | (d >>> 2)) & mask;
    a += ((b << 5) | (b >>> 27)) + (e ^ (c & (d ^ e))) + 0x5a827999 + w[i + 4];
    a &= mask;
    c = ((c << 30) | (c >>> 2)) & mask;
  }
  for (var i = 20; i < 40; i += 5) {
    e += ((a << 5) | (a >>> 27)) + (b ^ c ^ d) + 0x6ed9eba1 + w[i];
    e &= mask;
    b = ((b << 30) | (b >>> 2)) & mask;
    d += ((e << 5) | (e >>> 27)) + (a ^ b ^ c) + 0x6ed9eba1 + w[i + 1];
    d &= mask;
    a = ((a << 30) | (a >>> 2)) & mask;
    c += ((d << 5) | (d >>> 27)) + (e ^ a ^ b) + 0x6ed9eba1 + w[i + 2];
    c &= mask;
    e = ((e << 30) | (e >>> 2)) & mask;
    b += ((c << 5) | (c >>> 27)) + (d ^ e ^ a) + 0x6ed9eba1 + w[i + 3];
    b &= mask;
    d = ((d << 30) | (d >>> 2)) & mask;
    a += ((b << 5) | (b >>> 27)) + (c ^ d ^ e) + 0x6ed9eba1 + w[i + 4];
    a &= mask;
    c = ((c << 30) | (c >>> 2)) & mask;
  }
  for (var i = 40; i < 60; i += 5) {
    e +=
        ((a << 5) | (a >>> 27)) + ((b & c) | (d & (b | c))) + 0x8f1bbcdc + w[i];
    e &= mask;
    b = ((b << 30) | (b >>> 2)) & mask;
    d +=
        ((e << 5) | (e >>> 27)) +
        ((a & b) | (c & (a | b))) +
        0x8f1bbcdc +
        w[i + 1];
    d &= mask;
    a = ((a << 30) | (a >>> 2)) & mask;
    c +=
        ((d << 5) | (d >>> 27)) +
        ((e & a) | (b & (e | a))) +
        0x8f1bbcdc +
        w[i + 2];
    c &= mask;
    e = ((e << 30) | (e >>> 2)) & mask;
    b +=
        ((c << 5) | (c >>> 27)) +
        ((d & e) | (a & (d | e))) +
        0x8f1bbcdc +
        w[i + 3];
    b &= mask;
    d = ((d << 30) | (d >>> 2)) & mask;
    a +=
        ((b << 5) | (b >>> 27)) +
        ((c & d) | (e & (c | d))) +
        0x8f1bbcdc +
        w[i + 4];
    a &= mask;
    c = ((c << 30) | (c >>> 2)) & mask;
  }
  for (var i = 60; i < 80; i += 5) {
    e += ((a << 5) | (a >>> 27)) + (b ^ c ^ d) + 0xca62c1d6 + w[i];
    e &= mask;
    b = ((b << 30) | (b >>> 2)) & mask;
    d += ((e << 5) | (e >>> 27)) + (a ^ b ^ c) + 0xca62c1d6 + w[i + 1];
    d &= mask;
    a = ((a << 30) | (a >>> 2)) & mask;
    c += ((d << 5) | (d >>> 27)) + (e ^ a ^ b) + 0xca62c1d6 + w[i + 2];
    c &= mask;
    e = ((e << 30) | (e >>> 2)) & mask;
    b += ((c << 5) | (c >>> 27)) + (d ^ e ^ a) + 0xca62c1d6 + w[i + 3];
    b &= mask;
    d = ((d << 30) | (d >>> 2)) & mask;
    a += ((b << 5) | (b >>> 27)) + (c ^ d ^ e) + 0xca62c1d6 + w[i + 4];
    a &= mask;
    c = ((c << 30) | (c >>> 2)) & mask;
  }
  state[0] += a;
  state[1] += b;
  state[2] += c;
  state[3] += d;
  state[4] += e;
}

final Uint32List _state256 = Uint32List(8);
final Uint32List _words256 = Uint32List(64);

const List<int> _initial256 = [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];

/// The SHA-256 compression function (FIPS 180-4 §6.2.2) of the block that is in
/// the first 16 of [_words256], into [_state256].
void _rounds256() {
  const mask = 0xffffffff;
  final w = _words256;
  final k = _constants256;
  final state = _state256;
  // A word next to itself, 64 bits: a shift of it holds the rotation in
  // its lower half. What is above that half is cut off where a sum is kept.
  for (var i = 16; i < 64; i++) {
    final x = w[i - 15];
    final y = w[i - 2];
    final xx = x | (x << 32);
    final yy = y | (y << 32);
    w[i] =
        w[i - 16] +
        w[i - 7] +
        ((xx >>> 7) ^ (xx >>> 18) ^ (x >>> 3)) +
        ((yy >>> 17) ^ (yy >>> 19) ^ (y >>> 10));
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
        ((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) +
        (g ^ (e & (f ^ g))) +
        k[i] +
        w[i];
    d = (d + t) & mask;
    x = a | (a << 32);
    h =
        (t +
            ((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) +
            ((a & b) | (c & (a | b)))) &
        mask;
    x = d | (d << 32);
    t =
        g +
        ((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) +
        (f ^ (d & (e ^ f))) +
        k[i + 1] +
        w[i + 1];
    c = (c + t) & mask;
    x = h | (h << 32);
    g =
        (t +
            ((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) +
            ((h & a) | (b & (h | a)))) &
        mask;
    x = c | (c << 32);
    t =
        f +
        ((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) +
        (e ^ (c & (d ^ e))) +
        k[i + 2] +
        w[i + 2];
    b = (b + t) & mask;
    x = g | (g << 32);
    f =
        (t +
            ((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) +
            ((g & h) | (a & (g | h)))) &
        mask;
    x = b | (b << 32);
    t =
        e +
        ((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) +
        (d ^ (b & (c ^ d))) +
        k[i + 3] +
        w[i + 3];
    a = (a + t) & mask;
    x = f | (f << 32);
    e =
        (t +
            ((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) +
            ((f & g) | (h & (f | g)))) &
        mask;
    x = a | (a << 32);
    t =
        d +
        ((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) +
        (c ^ (a & (b ^ c))) +
        k[i + 4] +
        w[i + 4];
    h = (h + t) & mask;
    x = e | (e << 32);
    d =
        (t +
            ((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) +
            ((e & f) | (g & (e | f)))) &
        mask;
    x = h | (h << 32);
    t =
        c +
        ((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) +
        (b ^ (h & (a ^ b))) +
        k[i + 5] +
        w[i + 5];
    g = (g + t) & mask;
    x = d | (d << 32);
    c =
        (t +
            ((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) +
            ((d & e) | (f & (d | e)))) &
        mask;
    x = g | (g << 32);
    t =
        b +
        ((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) +
        (a ^ (g & (h ^ a))) +
        k[i + 6] +
        w[i + 6];
    f = (f + t) & mask;
    x = c | (c << 32);
    b =
        (t +
            ((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) +
            ((c & d) | (e & (c | d)))) &
        mask;
    x = f | (f << 32);
    t =
        a +
        ((x >>> 6) ^ (x >>> 11) ^ (x >>> 25)) +
        (h ^ (f & (g ^ h))) +
        k[i + 7] +
        w[i + 7];
    e = (e + t) & mask;
    x = b | (b << 32);
    a =
        (t +
            ((x >>> 2) ^ (x >>> 13) ^ (x >>> 22)) +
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

final Uint32List _constants256 = Uint32List.fromList(const [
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
