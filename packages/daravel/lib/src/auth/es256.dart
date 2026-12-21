import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pointycastle/api.dart'
    show PrivateKeyParameter, PublicKeyParameter;
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/secp256r1.dart';
import 'package:pointycastle/macs/hmac.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';

import 'native_ecdsa_p256.dart';
import 'p256_encoding.dart';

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

/// P-256's parameters, made once.
final ECDomainParameters _curve = ECCurve_secp256r1();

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
  final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
    ..init(
      true,
      PrivateKeyParameter<ECPrivateKey>(
        ECPrivateKey(p256Integer(privateKey), _curve),
      ),
    );
  final signature =
      signer.generateSignature(Uint8List.fromList(message)) as ECSignature;
  return Uint8List.fromList([
    ...p256Bytes(signature.r),
    ...p256Bytes(signature.s),
  ]);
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
  final point = _curve.curve.createPoint(
    p256Integer(publicKey.sublist(1, 33)),
    p256Integer(publicKey.sublist(33, 65)),
  );
  final verifier = ECDSASigner(SHA256Digest())
    ..init(false, PublicKeyParameter<ECPublicKey>(ECPublicKey(point, _curve)));
  return verifier.verifySignature(
    Uint8List.fromList(message),
    ECSignature(
      p256Integer(signature.sublist(0, 32)),
      p256Integer(signature.sublist(32)),
    ),
  );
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
  final point = (_curve.G * p256Integer(privateKey))!;
  return Uint8List.fromList([
    0x04,
    ...p256Bytes(point.x!.toBigInteger()!),
    ...p256Bytes(point.y!.toBigInteger()!),
  ]);
}
