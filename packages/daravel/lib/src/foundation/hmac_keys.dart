/// The weak-key rule of the HMAC keys Daravel derives from configuration:
/// signed URLs (`UrlSigner`) and HS256 JWTs (`HmacJwtKey`, `AuthManager`).
library;

/// The length of [key] without its trailing zero bytes: what HMAC keys
/// with, since it pads a key of up to its block size (64 bytes for
/// SHA-256) with zero bytes. An all-zero key has none: it is the empty
/// key, which anybody has.
int hmacEffectiveLength(List<int> key) {
  var length = key.length;
  while (length > 0 && key[length - 1] == 0) {
    length--;
  }
  return length;
}

/// The bytes a configured key must keep once its trailing zero bytes are
/// removed ([hmacEffectiveLength]). A random 32-byte key falls short with
/// odds of 2^-136; a placeholder such as `base64:AAAA...A=` does not.
const int minHmacEffectiveLength = 16;
