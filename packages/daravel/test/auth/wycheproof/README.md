# Wycheproof test vectors

`ed25519_test.json`, `ecdsa_secp256r1_sha256_p1363_test.json` and
`rsa_signature_2048_sha256_test.json` are the files of these names in
`testvectors_v1/` of
[Project Wycheproof](https://github.com/C2SP/wycheproof) at commit
`a3d5d1423f2592d6646836a45a21a1b209da9f4d` (2026-10-23), unchanged. They are
licensed under the Apache License 2.0, a copy of which is in `LICENSE`.

`test/auth/native_ed25519_test.dart` reads its 210 signatures: 198 are
asked of the Dart implementation and 190 of those of `libcrypto` as well;
the 12 that are not 64 bytes are asked of neither.

`test/auth/es256_test.dart` reads the 262 ECDSA P-256 SHA-256 signatures
(`r || s`, as a JWS writes them; 173 valid, 89 not). The wrappers,
`es256Verify` with the Dart implementation and `NativeEcdsaP256.verify`,
are each given all 262, but 71 of them, whose `r` or `s` is out of range
or whose length is wrong, are refused by a range check before either
backend: `pointycastle` and OpenSSL each see 191. The Dart implementation
answers all 191. OpenSSL accepts the 173 valid ones and refuses 13; on
the other 5 (tcId 169, 205, 208, 222 and 223) it reports an error rather
than a refusal, and `es256Verify` then asks the Dart implementation,
which refuses them. The tests count each of these, and fail when any
other call falls back.

`test/auth/rs256_vectors_test.dart` reads the 259 RSA PKCS#1 v1.5 SHA-256
signatures by keys of 2048 bits (9 valid, 249 not, most of them forged or
malformed paddings) and asks all of them of `rs256Verify`. The one marked
"acceptable" (tcId 8, a `DigestInfo` without its NULL) is refused. Two of
the valid ones are by a key of exponent 3, which `rs256Verify` computes and
`RsaJwtKey` does not take.
