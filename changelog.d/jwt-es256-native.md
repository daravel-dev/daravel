### Added

- `JWT_ALGO=ES256`: JWTs signed with ECDSA P-256 and SHA-256, as tymon/jwt-auth and firebase/php-jwt sign them, so a Laravel and a Daravel application that share a key pair accept each other's tokens (#524). `JWT_PRIVATE_KEY` and `JWT_PUBLIC_KEY` are PEM (SEC 1 or PKCS#8, and SubjectPublicKeyInfo), or `file://` and a path, as tymon reads them; the public key is derived from the private one when left out. An encrypted key, another curve or a malformed key is a `ConfigException` at boot, which names the setting and never quotes key material (the file path of a `file://` key and an unknown PEM label are still named); a SEC 1 or PKCS#8 key is read only when its whole structure is that of RFC 5915 or RFC 5208.
- `Es256JwtKey`, with `Es256JwtKey.fromPem` and `Es256JwtKey.fromJwk` (an EC P-256 JWK), and `JwtAlgorithm.es256`, for a `JwtCodec` (#524).
- On Linux, ES256 signs and verifies through the system's `libcrypto` (OpenSSL 3), some thirty times as fast as the Dart implementation (about 0.15 ms instead of 6 ms to verify a token), with a known-answer check when it is loaded; elsewhere, or with `DARAVEL_NATIVE_CRYPT=false`, `pointycastle` does. The Wycheproof ECDSA P-256 vectors and RFC 7515, A.3, are checked against each: 71 of the 262 vectors are refused by a range check before either backend (r or s out of range, a wrong length), so each backend sees 191: the Dart implementation answers all of them, `libcrypto` answers 186 (173 accepted, 13 refused), and for the other 5, on which OpenSSL reports an error, the Dart implementation answers (#524).

### Fixed

- Security: with `JWT_ALGO=EdDSA`, a `JWT_PRIVATE_KEY` or `JWT_PUBLIC_KEY` that is not base64 threw the decoder's `FormatException`, whose text quotes the value: the private seed could reach the boot log and error trackers. It is a `ConfigException` that names the setting only (#524).

### Upgrade notes

- `daravel` depends on `pointycastle` (^4.0.0), for ES256 where `libcrypto` is not used (#524).
- ES256 signatures are not deterministic: signing the same claims twice gives two different tokens, both valid. Compare claims, never tokens (#524).
- Breaking: `JwtAlgorithm` has a new value, `es256`, and the sealed `JwtKey` a new subtype, `Es256JwtKey`: an exhaustive `switch` over either in application code needs a case for it (#524).
