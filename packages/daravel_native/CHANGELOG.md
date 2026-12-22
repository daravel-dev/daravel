# Changelog

## Unreleased

Not on pub.dev yet: first published with Daravel 1.31.0.

- First release, experimental: a native HTTP engine for Daravel (`withNativeEngine()`, then `DARAVEL_ENGINE=native`), with `dart:io` as the fallback where the native library cannot run. Run it only behind a reverse proxy that frames request bodies again; chunked request bodies are refused with `411` unless `HTTP_NATIVE_CHUNKED_BODIES=true`. WebSockets are not served by it. It needs glibc 2.28 or later on Linux (no musl), and AVX and AES on x64. Its library is that of Serverpod's `relic_native`. See the [guide](https://daravel.dev/deployment.html#native-http-engine-experimental).

## 1.30.0-rc.1

- Version number aligned with Daravel 1.30.0-rc.1; this package was not published at this version. See the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
