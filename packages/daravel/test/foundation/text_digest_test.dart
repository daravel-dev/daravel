import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' show Hash, sha1, sha256;
import 'package:daravel/src/foundation/hmac_sha256.dart' show sha256Hex;
import 'package:daravel/src/foundation/text_digest.dart';
import 'package:test/test.dart';

void main() {
  test('the examples of FIPS 180-4', () {
    const two = 'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq';
    expect(sha1Hex('abc'), 'a9993e364706816aba3e25717850c26c9cd0d89d');
    expect(sha1Hex(two), '84983e441c3bd26ebaae4aa1f95129e5e54670f1');
    expect(sha1Hex(''), 'da39a3ee5e6b4b0d3255bfef95601890afd80709');
    expect(
      sha256Hex('abc'),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    expect(
      sha256Hex(two),
      '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
    );
    expect(
      sha256Hex(''),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
  });

  for (final (name, ours, theirs) in <(String, String Function(String), Hash)>[
    ('sha1Hex', sha1Hex, sha1),
    ('sha256Hex', sha256Hex, sha256),
  ]) {
    test('$name is the digest of package:crypto, for every length', () {
      final random = Random(1804);
      String expected(String text) =>
          theirs.convert(utf8.encode(text)).toString();
      for (var length = 0; length < 300; length++) {
        final ascii = String.fromCharCodes([
          for (var i = 0; i < length; i++) random.nextInt(128),
        ]);
        // Letters of two, three and four bytes, and halves of a pair, which
        // are written as U+FFFD.
        final wide = String.fromCharCodes([
          for (var i = 0; i < length; i++)
            const [0x61, 0xe9, 0x20ac, 0xd83d, 0xde00][random.nextInt(5)],
        ]);
        for (final text in [ascii, wide]) {
          // Twice, with another text between: nothing stays of one.
          expect(ours(text), expected(text));
          ours('x' * random.nextInt(200));
          expect(ours(text), expected(text));
        }
      }
      final long = 'daravel ' * 20001;
      expect(ours(long), expected(long));
    });
  }
}
