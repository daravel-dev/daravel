import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'hashing.dart' show constantTimeBytesEquals;

/// DER prefix of a SHA-256 `DigestInfo` (RFC 8017 §9.2, note 1).
const List<int> _sha256DigestInfo = [
  0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, //
  0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
];

final BigInt _byteMask = BigInt.from(0xff);

/// The big-endian unsigned integer in [bytes] (OS2IP, RFC 8017 §4.2).
BigInt rsaInteger(List<int> bytes) {
  var value = BigInt.zero;
  for (final byte in bytes) {
    value = (value << 8) | BigInt.from(byte);
  }
  return value;
}

/// Whether [signature] is the RS256 signature (RSASSA-PKCS1-v1_5 with
/// SHA-256, RFC 8017 §8.2.2) of [message] by the public key of [modulus]
/// and [exponent], which `RsaJwtKey` has checked.
///
/// The expected encoded message is built and compared whole
/// (EMSA-PKCS1-v1_5, §9.2). The padding is never parsed: verifiers that
/// did accepted Bleichenbacher's forgeries of 2006, for small exponents,
/// and their later variants.
///
/// Pure Dart, on the calling isolate: about 0.1 ms with a key of 2048
/// bits and 0.5 ms with 4096, compiled ahead of time.
bool rs256Verify(
  BigInt modulus,
  BigInt exponent,
  List<int> message,
  List<int> signature,
) {
  final length = (modulus.bitLength + 7) ~/ 8;
  if (signature.length != length) {
    return false;
  }
  final s = rsaInteger(signature);
  if (s >= modulus) {
    return false;
  }
  var rest = s.modPow(exponent, modulus);
  final encoded = Uint8List(length);
  for (var i = length - 1; i >= 0 && rest > BigInt.zero; i--) {
    encoded[i] = (rest & _byteMask).toInt();
    rest >>= 8;
  }
  final digest = crypto.sha256.convert(message).bytes;
  final hashAt = length - digest.length;
  final infoAt = hashAt - _sha256DigestInfo.length;
  // 0x00 0x01 0xff... 0x00 DigestInfo. With 2048 bits or more there is
  // room for far more than the 8 bytes of 0xff the encoding requires.
  final expected = Uint8List(length)
    ..[1] = 0x01
    ..fillRange(2, infoAt - 1, 0xff)
    ..setAll(infoAt, _sha256DigestInfo)
    ..setAll(hashAt, digest);
  return constantTimeBytesEquals(expected, encoded);
}
