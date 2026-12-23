import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:daravel/src/foundation/hmac_sha256.dart';
import 'package:test/test.dart';

void main() {
  test('the test cases of RFC 4231', () {
    Uint8List of(int byte, int count) =>
        Uint8List(count)..fillRange(0, count, byte);
    final cases = <(List<int>, List<int>, String)>[
      (
        of(0x0b, 20),
        utf8.encode('Hi There'),
        'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7',
      ),
      (
        utf8.encode('Jefe'),
        utf8.encode('what do ya want for nothing?'),
        '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843',
      ),
      (
        of(0xaa, 20),
        of(0xdd, 50),
        '773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe',
      ),
      (
        of(0xaa, 131),
        utf8.encode('Test Using Larger Than Block-Size Key - Hash Key First'),
        '60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54',
      ),
    ];
    for (final (key, message, expected) in cases) {
      expect(HmacSha256(key).hex(Uint8List.fromList(message)), expected);
    }
  });

  test('is the HMAC of package:crypto, for every length', () {
    final random = Random(2104);
    Uint8List bytes(int length) => Uint8List.fromList([
      for (var i = 0; i < length; i++) random.nextInt(256),
    ]);
    for (var length = 0; length < 400; length++) {
      final key = bytes(random.nextInt(150));
      final message = bytes(length);
      final mac = HmacSha256(key);
      final expected = Hmac(sha256, key).convert(message);
      // Twice, with another message between: nothing stays of one.
      expect(mac.convert(message), expected.bytes);
      mac.convert(bytes(random.nextInt(200)));
      expect(mac.hex(message), '$expected');
    }
    final long = bytes(100003);
    expect(
      HmacSha256(long).convert(long),
      Hmac(sha256, long).convert(long).bytes,
    );
  });

  test('knows its key by its bytes', () {
    final key = Uint8List.fromList([1, 2, 3]);
    final mac = HmacSha256(key);
    expect(mac.isFor([1, 2, 3]), isTrue);
    expect(mac.isFor([1, 2]), isFalse);
    expect(mac.isFor([1, 2, 3, 0]), isFalse);
    key[0] = 9;
    expect(mac.isFor(key), isFalse);
  });
}
