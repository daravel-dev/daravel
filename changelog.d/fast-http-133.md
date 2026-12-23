### Changed

- A request costs the framework less CPU time; what it answers is the same. Measured on one core over real sockets, a short JSON answer went from 27 to 18 µs on the native engine and from 74 to 46 on `dart:io`, one behind `throttle` and `auth:jwt` from 48 to 35 and from 110 to 80, and one with an encrypted session cookie and CSRF from 149 to 85 and from 240 to 150. The middleware chain is put together once per route, headers are copied when they change, request ids no longer ask the system for each one, and the keys of encrypted cookies and HS256 tokens are prepared once.
- A JSON body that is read and validated costs less too: 38 to 26 µs on the native engine for a small one, 106 to 70 on `dart:io`. The parsed rules of a text such as `'required|string|max:255'` are kept for the next request.
- On `dart:io`, a response held in memory up to 32 KiB goes out in one write, with its headers; it was two, and often two packets.
