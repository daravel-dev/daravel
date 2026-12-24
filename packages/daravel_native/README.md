<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_native

English · [Bahasa Indonesia](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_native/README.id.md)

**Experimental.** A native HTTP engine for
[Daravel](https://pub.dev/packages/daravel): connections, HTTP/1.1 parsing
and response framing run in a native library, and the application runs in
Dart as before. `dart:io` stays Daravel's default engine.

```bash
dartisan install native      # or: dart pub add daravel_native
```

Register the engine in the application, then choose it with
`DARAVEL_ENGINE=native`:

```dart
Application createApp() => Application.configure(basePath: '.')
    .withNativeEngine()
    .withRouting(api: apiRoutes)
    .create();
```

```bash
dart run bin/dartisan.dart build   # dart build cli: bundles the library
DARAVEL_ENGINE=native build/server/bundle/bin/server
```

- Run it only behind a reverse proxy that frames request bodies again
  (nginx with its default request buffering, Caddy, HAProxy), never with
  clients connecting to it directly: the library's request framing
  differs from `dart:io`'s in ways a proxy in front may not share. A
  chunked request body is refused with `411` unless
  `HTTP_NATIVE_CHUNKED_BODIES=true`, which is for such a proxy only.
- Build with `dart build cli` (or run with `dart run`). `dart compile exe`
  refuses packages with build hooks, and this one has one.
- Linux (glibc 2.28 or newer), macOS and Windows, on x64 or arm64. On musl
  (Alpine), an older glibc, another target or a CPU without the
  instructions the library was built for (AVX and AES on x64), the server
  logs why and serves with `dart:io`; `dartisan doctor` says it before. On Windows the CPU check needs Windows 10 2004 or later
  (older Windows serves with `dart:io`) and cannot see AES: on a CPU with
  AVX but without AES-NI, set `DARAVEL_ENGINE=io`.
- `DARAVEL_ENGINE` with another name than `io`, `native` or one the
  application registers itself stops the start with an error.
- WebSocket routes answer 501 on `relic_native`: serve them with
  `DARAVEL_ENGINE=io`, or on Daravel's own core (below). `dartisan reverb:start` serves with `dart:io`
  whatever `DARAVEL_ENGINE` says.
- With several isolates, a worker that is lost (an `OutOfMemoryError`, say)
  ends the server with exit code 1 instead of being replaced: the library
  would go on handing it connections. (On Daravel's own core only
  that worker is replaced, as on `dart:io`.) Run the server under something that
  starts it again after a failure (systemd's `Restart=on-failure`, Docker's
  `--restart unless-stopped`).

What differs from `dart:io` (request framing, header limits, `Expect`,
methods, unread bodies, the `Date` header, the drain on shutdown) and the
`HTTP_NATIVE_*` settings are in the guide:
<https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#native-http-engine-experimental>.

## What is inside, and licences

daravel_native is MIT-licensed, like the rest of Daravel. The engine runs on one
of two libraries, and the server says at its start which one it took:

- **Daravel's own core**, written in Rust, in
  [`native/`](https://github.com/daravel-dev/daravel/tree/main/packages/daravel_native/native).
  A build fetches the released library of its platform once and checks its
  SHA-256; `core: false` under `hooks: user_defines: daravel_native:` in the
  `pubspec.yaml` of the application (of the workspace, in one) fetches nothing.
  It is experimental. No library of it has been released yet, so for now the
  other one serves;
  [the guide](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#daravels-own-core)
  says more.
- That of [`relic_native`](https://pub.dev/packages/relic_native)
  (BSD-3-Clause), part of Serverpod's Relic, where the build has no library of
  the core, or with `HTTP_NATIVE_BACKEND=relic`.

The package and its settings are named after their role, so they stay
whichever library it is. It is an
independent Daravel package, not affiliated with, sponsored by or endorsed
by Serverpod AB or the Relic authors.

`dart build cli` adds a prebuilt native library from relic_native to your
bundle. That library statically includes AWS-LC (Apache-2.0/ISC, with MIT
and MIT-0 parts), zlib (Zlib licence), zio and ztls (MIT), the Zig runtime
(MIT, with code from musl) and, on Windows, parts of mingw-w64. None of these is copyleft, and none asks for
an acknowledgement in advertising (gdtoa, in mingw-w64, only forbids
using Lucent's name in it). On Linux it also holds a few objects of glibc's
`libc_nonshared` (LGPL-2.1-or-later, with glibc's exception for linking
them into any program). If you distribute your application (a Docker image,
an installer, a customer's server), include this package's
[THIRD_PARTY_NOTICES.md](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_native/THIRD_PARTY_NOTICES.md)
with the library: it holds the AWS-LC licence and NOTICE that Apache-2.0
requires. An application licensed GPL-2.0-only should not distribute the
library, since Apache-2.0 is not compatible with GPL-2.0.

"Laravel" is a trademark of Laravel Holdings Inc.; "Dart" is a trademark of
Google LLC. Daravel is an independent project, not affiliated with or
endorsed by any of them.
