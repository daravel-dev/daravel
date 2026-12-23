### Changed

- A request costs the framework less CPU time; what it answers is the same. Measured on one core over real sockets, a short JSON answer went from 27 to 18 µs on the native engine and from 74 to 46 on `dart:io`, one behind `throttle` and `auth:jwt` from 48 to 33 and from 110 to 80, and one with an encrypted session cookie and CSRF from 147 to 65 and from 240 to 130. The middleware chain is put together once per route, headers are copied when they change, request ids no longer ask the system for each one, and the keys of encrypted cookies and HS256 tokens are prepared once.
- A JSON body that is read and validated costs less too: 38 to 26 µs on the native engine for a small one, 106 to 70 on `dart:io`. The parsed rules of a text such as `'required|string|max:255'` are kept for the next request.
- On `dart:io`, a response held in memory up to 32 KiB goes out in one write, with its headers; it was two, and often two packets.
- On Linux, `Crypt`, encrypted cookies and `HS256` tokens use the system's `libcrypto` (OpenSSL 3) for AES-256-CBC, AES-256-GCM and HMAC-SHA256, as EdDSA and ES256 tokens do: the same payloads, about 20 µs less for a request with a session cookie. Without the library, on other systems and with `DARAVEL_NATIVE_CRYPT=false` in the environment of the process, the Dart implementation does it. Keys, tokens and initialisation vectors come from one `getrandom` call instead of one per four bytes.

### Fixed

- `Crypt.decryptString` throws `DecryptException` for a payload with a right MAC whose value is not whole AES blocks; it threw `ArgumentError`. A padding with a wrong first byte is refused, as in Laravel.
