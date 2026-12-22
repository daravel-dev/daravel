import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Keys and tokens for the tests of JwksVerifier. The key is RFC 7515
/// A.2's, whose private exponent is published: every forgery made with it
/// is one that only the check under test stops.
const rsaN =
    'ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddx'
    'HmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMs'
    'D1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSH'
    'SXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdV'
    'MTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8'
    'NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ';
const rsaD =
    'Eq5xpGnNCivDflJsRQBXHx1hdR1k6Ulwe2JZD50LpXyWPEAeP88vLNO97I'
    'jlA7_GQ5sLKMgvfTeXZx9SE-7YwVol2NXOoAJe46sui395IW_GO-pWJ1O0'
    'BkTGoVEn2bKVRUCgu-GjBVaYLU6f3l9kJfFNS3E0QbVdxzubSu3Mkqzjkn'
    '439X0M_V51gfpRLI9JYanrC4D4qAdGcopV_0ZHHzQlBjudU2QvXt4ehNYT'
    'CBr6XCLQUShb1juUO1ZdiYoFaFQT5Tw8bGUl_x_jTj3ccPDVZFD9pIuhLh'
    'BOneufuBiB4cS98l2SR_RQyGWSeWjnczT0QU91p1DhOVRuOopznQ';

List<int> decode64(String text) => base64Url.decode(base64Url.normalize(text));
String encode64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
String segment(Object? json) => encode64(utf8.encode(jsonEncode(json)));

BigInt integer(List<int> bytes) =>
    bytes.fold(BigInt.zero, (value, byte) => (value << 8) | BigInt.from(byte));

List<int> octets(BigInt value, int length) {
  final out = Uint8List(length);
  var rest = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (rest & BigInt.from(0xff)).toInt();
    rest >>= 8;
  }
  return out;
}

final BigInt modulus = integer(decode64(rsaN));
final BigInt privateExponent = integer(decode64(rsaD));

const digestInfo = [
  0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, //
  0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
];

/// The private-key operation on an encoded message, right or wrong.
List<int> rsaRaw(List<int> encoded) {
  if (encoded.length != 256) {
    throw ArgumentError.value(encoded.length, 'encoded', 'not 256 bytes');
  }
  return octets(integer(encoded).modPow(privateExponent, modulus), 256);
}

List<int> pkcs1(List<int> hash) => [
  0x00,
  0x01,
  ...List.filled(256 - 3 - digestInfo.length - hash.length, 0xff),
  0x00,
  ...digestInfo,
  ...hash,
];

List<int> sha256(String text) => crypto.sha256.convert(utf8.encode(text)).bytes;

Map<String, Object?> rsaJwk({
  String? kid = 'k1',
  String n = rsaN,
  String e = 'AQAB',
  Map<String, Object?> extra = const {},
}) => {'kty': 'RSA', 'n': n, 'e': e, 'kid': ?kid, ...extra};

final testNow = DateTime.utc(2026, 12, 22, 6);
int secondsAt(Duration offset) =>
    testNow.add(offset).millisecondsSinceEpoch ~/ 1000;

Map<String, Object?> claimsOf([Map<String, Object?> extra = const {}]) => {
  'iss': 'https://issuer.example',
  'aud': 'my-app',
  'sub': 'user-1',
  'iat': secondsAt(Duration.zero),
  'exp': secondsAt(const Duration(hours: 1)),
  ...extra,
};

/// A token whose signature is right for RS256, whatever its header says.
String tokenOf({
  Map<String, Object?> header = const {'alg': 'RS256', 'kid': 'k1'},
  Map<String, Object?>? claims,
  List<int> Function(String input)? sign,
}) {
  final input = '${segment(header)}.${segment(claims ?? claimsOf())}';
  final signature = sign == null ? rsaRaw(pkcs1(sha256(input))) : sign(input);
  return '$input.${encode64(signature)}';
}

Matcher refused([String? message]) => throwsA(
  message == null
      ? isA<JwtException>()
      : isA<JwtException>().having((e) => e.message, 'message', message),
);

/// Another modulus of 2048 bits: that of the file's key plus two, which no
/// signature here is made for.
final String otherModulus = encode64(octets(modulus + BigInt.two, 256));

final class Records implements LogHandler {
  final List<String> messages = [];

  @override
  void handle(LogRecord record) => messages.add(record.message);

  @override
  Future<void> close() async {}
}
