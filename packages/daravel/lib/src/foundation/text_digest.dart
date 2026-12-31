import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:meta/meta.dart';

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
  if (putShortText(text, _words)) {
    _rounds();
  } else {
    _hashLong(utf8.encode(text));
  }
  return hexOfWords(_state);
}

/// Puts [text] with what ends a message, the 1 bit and the length in bits, into
/// the first 16 of [words]: the one block that SHA-1 and SHA-256 make of it.
/// False, with nothing said about the words, for a text that is not ASCII or
/// takes more than a block.
@internal
bool putShortText(String text, Uint32List words) {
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
@internal
String hexOfWords(Uint32List words) {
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

void _hashLong(Uint8List message) {
  final length = message.length;
  var at = 0;
  for (; at + _blockBytes <= length; at += _blockBytes) {
    _compress(message, at);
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
  _compress(tail, 0);
  if (end > _blockBytes) {
    _compress(tail, _blockBytes);
  }
}

const int _blockBytes = 64;

final Uint32List _state = Uint32List(5);
final Uint8List _tail = Uint8List(2 * _blockBytes);
final Uint32List _words = Uint32List(80);

/// The SHA-1 compression function (FIPS 180-4 §6.1.2) of the block of [bytes]
/// at [from], into [_state].
void _compress(Uint8List bytes, int from) {
  final w = _words;
  for (var i = 0, at = from; i < 16; i++, at += 4) {
    w[i] =
        (bytes[at] << 24) |
        (bytes[at + 1] << 16) |
        (bytes[at + 2] << 8) |
        bytes[at + 3];
  }
  _rounds();
}

/// [_compress] of the block that is in the first 16 of [_words].
void _rounds() {
  const mask = 0xffffffff;
  final w = _words;
  for (var i = 16; i < 80; i++) {
    final x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16];
    w[i] = (x << 1) | (x >>> 31);
  }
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
