### Changed

- `dart:io` on Linux: a new connection costs a server with one isolate a fifth to a quarter less CPU as long as it keeps up (158 instead of 202 µs at 2,000 connections a second in our test, request and response included). An isolate listened four times on its port, and each of the four asked the kernel up to four times for every connection. It listens once now, and four times when connections wait: while it is busy with other requests or refuses some, and when it stops. A server with several isolates gains nothing measurable, and requests on kept connections cost what they did.
