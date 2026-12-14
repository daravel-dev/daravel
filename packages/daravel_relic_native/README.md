<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_relic_native

English · [Bahasa Indonesia](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_relic_native/README.id.md)

An experimental native HTTP engine for [Daravel](https://pub.dev/packages/daravel),
on Serverpod's [`relic_native`](https://pub.dev/packages/relic_native):
connections, HTTP/1.1 parsing and response framing run in a native
library, and the application runs in Dart as before. `dart:io` stays
Daravel's default engine.

```bash
dart pub add daravel_relic_native
```

Register the engine in the application, then choose it with
`DARAVEL_ENGINE=relic`:

```dart
Application createApp() => Application.configure(basePath: '.')
    .withRelicEngine()
    .withRouting(api: apiRoutes)
    .create();
```

```bash
dart run bin/dartisan.dart build   # dart build cli: bundles the library
DARAVEL_ENGINE=relic build/server/bundle/bin/server
```

- Build with `dart build cli` (or run with `dart run`). `dart compile exe`
  leaves the native library out; the server then logs a warning and serves
  with `dart:io`.
- Linux (glibc 2.28 or newer, x64 or arm64), macOS and Windows (x64 or
  arm64). On musl (Alpine), an older glibc or a CPU without the
  instructions the library was built for, the server logs why and serves
  with `dart:io`.
- WebSocket routes answer 501 on this engine: serve them with
  `DARAVEL_ENGINE=io`. Load shedding (`HTTP_MAX_IN_FLIGHT`) is not applied
  yet.

What differs from `dart:io` (header limits, `100 Continue`, methods, the
`Date` header, the drain on shutdown) is listed in the guide:
<https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#relic-http-engine-experimental>.

## Licences

daravel_relic_native is MIT-licensed, like the rest of Daravel. It is
built on relic_native (BSD-3-Clause), part of Serverpod's Relic, and is an
independent Daravel package, not affiliated with, sponsored by or endorsed
by Serverpod AB or the Relic authors.

`dart build cli` adds a prebuilt native library from relic_native to your
bundle. That library statically includes AWS-LC (Apache-2.0/ISC, with MIT
and MIT-0 parts), zio and ztls (MIT), the Zig runtime (MIT) and, on
Windows, parts of mingw-w64. None of these is copyleft, and none has an
advertising clause. On Linux it also holds a few objects of glibc's
`libc_nonshared` (LGPL-2.1-or-later, with glibc's exception for linking
them into any program). If you distribute your application (a Docker image,
an installer, a customer's server), include this package's
[THIRD_PARTY_NOTICES.md](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_relic_native/THIRD_PARTY_NOTICES.md)
with the library: it holds the AWS-LC licence and NOTICE that Apache-2.0
requires. An application licensed GPL-2.0-only should not distribute the
library, since Apache-2.0 is not compatible with GPL-2.0.

"Laravel" is a trademark of Laravel Holdings Inc.; "Dart" is a trademark of
Google LLC. Daravel is an independent project, not affiliated with or
endorsed by any of them.
