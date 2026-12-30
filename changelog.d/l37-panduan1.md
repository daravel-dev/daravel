### Fixed

- The errors of a missing or broken `JWT_PUBLIC_KEY` or `JWT_PRIVATE_KEY` under `JWT_ALGO=EdDSA` say how a pair is made (`Ed25519JwtKey.generate()`). They named a command that does not exist, `dartisan jwt:keygen`.
