### Changed

- On Linux, an EdDSA key that signs with the system's `libcrypto` builds its native key once, at its first token, instead of for every token: building it derives the public key, which was half the work of a signature, so signing takes about half as long (#523). The native key is kept beside the key object for the later tokens, used only while the key's seed holds the bytes it was built from, and freed when it is replaced or the key object is collected; the tokens are the same, byte for byte.
