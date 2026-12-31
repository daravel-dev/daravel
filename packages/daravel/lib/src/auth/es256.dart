import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:meta/meta.dart';

import 'native_ecdsa_p256.dart';
import 'p256_encoding.dart';
import 'p256_point.dart';

/// Whether [es256Sign], [es256Verify] and [es256PublicKeyOf] may use
/// [NativeEcdsaP256]. Tests of the Dart implementation turn it off.
@visibleForTesting
bool es256UseNative = true;

/// Called with `sign`, `verify` or `publicKeyOf` when [NativeEcdsaP256]
/// was asked and gave no answer, so the Dart implementation answered; not
/// called where the library is not used at all. Tests count the calls
/// the library did not answer itself.
@visibleForTesting
void Function(String operation)? es256OnFallback;

/// The ES256 signature (`r || s`, 64 bytes) of [message] by [privateKey],
/// a scalar [p256IsPrivateKey] accepts.
///
/// [NativeEcdsaP256] signs where it is available, with a random nonce;
/// elsewhere, or when it fails, the Dart implementation does, with the
/// nonce of RFC 6979. Either signature verifies with either
/// implementation, and with any other.
Uint8List es256Sign(List<int> privateKey, List<int> message) {
  if (es256UseNative && NativeEcdsaP256.available) {
    final signature = NativeEcdsaP256.sign(privateKey, message);
    if (signature != null) {
      return signature;
    }
    es256OnFallback?.call('sign');
  }
  final d = p256Integer(privateKey);
  final e = _digest(message);
  for (final k in _nonces(d, e)) {
    final r = (P256Point.generator * k).affine.$1 % p256Order;
    final s = k.modInverse(p256Order) * (e + d * r) % p256Order;
    if (r != BigInt.zero && s != BigInt.zero) {
      return Uint8List.fromList([...p256Bytes(r), ...p256Bytes(s)]);
    }
  }
  throw StateError('No nonce gave a signature.');
}

/// The number that ECDSA signs for [message]: its SHA-256.
BigInt _digest(List<int> message) => p256Integer(sha256.convert(message).bytes);

/// The nonces of RFC 6979, section 3.2, for the private key [d] and the
/// digest [e]: the first is the one, unless it gives a signature with a 0.
Iterable<BigInt> _nonces(BigInt d, BigInt e) sync* {
  final seed = [...p256Bytes(d), ...p256Bytes(e % p256Order)];
  var key = List<int>.filled(32, 0);
  var value = List<int>.filled(32, 1);
  List<int> mac(List<int> data) => Hmac(sha256, key).convert(data).bytes;
  for (final step in const [0, 1]) {
    key = mac([...value, step, ...seed]);
    value = mac(value);
  }
  while (true) {
    value = mac(value);
    final k = p256Integer(value);
    if (k > BigInt.zero && k < p256Order) {
      yield k;
    }
    key = mac([...value, 0]);
    value = mac(value);
  }
}

/// Whether [signature] (`r || s`) is the ES256 signature of [message] by
/// [publicKey], an uncompressed point [p256IsPublicKey] accepts.
///
/// A signature that is not 64 bytes, or whose `r` or `s` is not from 1 to
/// n - 1, is refused before either implementation is asked. Then
/// [NativeEcdsaP256] answers where it is available, and the Dart
/// implementation where it is not or cannot answer: OpenSSL reports an
/// error rather than a refusal for 5 of the 262 Wycheproof vectors (a
/// point at infinity met while verifying, a public key that shares its x
/// with the generator), all invalid, which the Dart implementation then
/// refuses. Of the others, the library accepts the 173 valid ones and
/// refuses 13; the 71 with r or s out of range never reach it.
bool es256Verify(List<int> publicKey, List<int> message, List<int> signature) {
  if (!p256SignatureInRange(signature)) {
    return false;
  }
  if (es256UseNative && NativeEcdsaP256.available) {
    final valid = NativeEcdsaP256.verify(publicKey, message, signature);
    if (valid != null) {
      return valid;
    }
    es256OnFallback?.call('verify');
  }
  final r = p256Integer(signature.sublist(0, 32));
  final inverse = p256Integer(signature.sublist(32)).modInverse(p256Order);
  final point = P256Point.sum(
    _digest(message) * inverse % p256Order,
    P256Point.generator,
    r * inverse % p256Order,
    P256Point.of(publicKey),
  );
  return !point.isInfinity && point.affine.$1 % p256Order == r;
}

/// The uncompressed public point of [privateKey]: by [NativeEcdsaP256]
/// where it is available, by the Dart implementation otherwise (a scalar
/// multiplication, some milliseconds).
Uint8List es256PublicKeyOf(List<int> privateKey) {
  if (es256UseNative && NativeEcdsaP256.available) {
    final point = NativeEcdsaP256.publicKeyOf(privateKey);
    if (point != null) {
      return point;
    }
    es256OnFallback?.call('publicKeyOf');
  }
  final (x, y) = (P256Point.generator * p256Integer(privateKey)).affine;
  return Uint8List.fromList([0x04, ...p256Bytes(x), ...p256Bytes(y)]);
}
