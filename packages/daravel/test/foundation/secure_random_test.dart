import 'dart:typed_data';

import 'package:daravel/src/foundation/secure_random.dart';
import 'package:daravel/src/support/request_id.dart';
import 'package:test/test.dart';

void main() {
  test('the block function is ChaCha20 (RFC 8439 §2.3.2)', () {
    // The key 00:01:02:...:1f, the counter 1 and the nonce
    // 00:00:00:09:00:00:00:4a:00:00:00:00, as little-endian words.
    final key = Uint32List.fromList([
      0x03020100, 0x07060504, 0x0b0a0908, 0x0f0e0d0c, //
      0x13121110, 0x17161514, 0x1b1a1918, 0x1f1e1d1c,
    ]);
    final out = Uint32List(16);
    chaCha20Block(key, 1, 0x09000000, 0x4a000000, 0, out);
    expect(out, [
      0xe4e7f110, 0x15593bd1, 0x1fdd0f50, 0xc47120a3, //
      0xc7f4d1c7, 0x0368c033, 0x9aaa2204, 0x4e6cd4c3,
      0x466482d2, 0x09aa9f07, 0x05d7c214, 0xa2028bd9,
      0xd19c12b5, 0xb94e16de, 0xe883d0cb, 0x4e3c50a2,
    ]);
  });

  test('ids do not repeat, across refills too', () {
    final seen = <String>{};
    for (var i = 0; i < 100000; i++) {
      final id = RequestId.generate();
      if (i < 100) {
        expect(id, matches(RegExp(r'^[0-9a-f]{24}$')));
        expect(RequestId.isValid(id), isTrue);
      }
      expect(seen.add(id), isTrue, reason: 'id $i came before: $id');
    }
  });

  test('every bit of a word is set about half of the time', () {
    const draws = 40000;
    final ones = List<int>.filled(32, 0);
    for (var i = 0; i < draws; i++) {
      final word = IdRandom.instance.nextWord();
      for (var bit = 0; bit < 32; bit++) {
        ones[bit] += (word >> bit) & 1;
      }
    }
    // Six standard deviations: once in half a billion runs by chance.
    for (final count in ones) {
      expect(count, closeTo(draws / 2, 600));
    }
  });

  test('random bytes have the length asked for, and no byte left at zero', () {
    for (final length in [0, 1, 3, 4, 5, 12, 16, 31]) {
      final merged = Uint8List(length);
      for (var i = 0; i < 64; i++) {
        final bytes = secureRandomBytes(length);
        expect(bytes, hasLength(length));
        for (var at = 0; at < length; at++) {
          merged[at] |= bytes[at];
        }
      }
      expect(merged, everyElement(0xff));
    }
  });
}
