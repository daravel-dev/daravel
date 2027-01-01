### Changed

- `daravel_native`: a request on the native core costs less. A target that comes again and again (`/api/hello`, not one with a query) is read once and not for each request, the lines that every answer begins with are kept ready, and the open requests are found by the place of their connection. Counted in instructions, `GET /api/hello` costs about 6 % less for it.
- `daravel_native`: its native core 0.2.0 does less for a request too. It reads the head where it lies, puts a short answer together once, and wakes an idle isolate once and not twice for a client that connects. With it `GET /api/hello` costs about 11 % fewer instructions than in 1.37 and the first request of a new connection about 17 % fewer.
- A request on the default engine (`dart:io`) costs less: the names of its fields, the same few each time, are not looked at letter by letter again. Counted in instructions, `GET /api/hello` costs about 2 % less.
