# Wycheproof test vectors

`ed25519_test.json` is `testvectors_v1/ed25519_test.json` and
`ecdsa_secp256r1_sha256_p1363_test.json` is
`testvectors_v1/ecdsa_secp256r1_sha256_p1363_test.json` of
[Project Wycheproof](https://github.com/C2SP/wycheproof) at commit
`a3d5d1423f2592d6646836a45a21a1b209da9f4d` (2026-10-23), unchanged. They are
licensed under the Apache License 2.0, a copy of which is in `LICENSE`.

`test/auth/native_ed25519_test.dart` reads its 210 signatures: 198 are
asked of the Dart implementation and 190 of those of `libcrypto` as well;
the 12 that are not 64 bytes are asked of neither.

`test/auth/es256_test.dart` reads the 262 ECDSA P-256 SHA-256 signatures
(`r || s`, as a JWS writes them; 173 valid, 89 not). The Dart
implementation (`pointycastle`) is asked all 262. `libcrypto` is asked
all 262 directly: it accepts the 173 valid ones and refuses 13; it gives
no answer for 71 whose `r` or `s` is out of range or whose length is
wrong (`es256Verify` refuses those before it asks either implementation)
and for 5 in range on which OpenSSL reports an error rather than a
refusal (tcId 169, 205, 208, 222 and 223), which `es256Verify` then asks
of the Dart implementation, and which it refuses. The tests count each
of these, and fail when any other call falls back.
