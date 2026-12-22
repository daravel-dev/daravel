### Upgrade notes

- Breaking: `JwtCodec.verify` and `JwtCodec.decodeUnverified` refuse a token whose segments are not base64url without padding (RFC 7515 §2): one with `=` or `%3D` at the end of a segment, or with `+` and `/` of the standard alphabet. Before, such a token was read as the one it stands for, so one token had several spellings. The JWT guard treats it as any refused token. tymon/jwt-auth, firebase/php-jwt, Google, Firebase and Daravel write none, only issuers that encode by hand do; the keys of a JSON Web Key Set may still be padded (#1030).
