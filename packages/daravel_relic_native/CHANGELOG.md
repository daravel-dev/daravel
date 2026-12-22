# Changelog

## Unreleased

Not on pub.dev yet: first published with Daravel 1.31.0.

- First release, experimental: a native HTTP engine for Daravel on Serverpod's `relic_native` (`withRelicEngine()`, then `DARAVEL_ENGINE=relic`), with `dart:io` as the fallback where the native library cannot run. Run it only behind a reverse proxy that frames request bodies again; chunked request bodies are refused with `411` unless `HTTP_RELIC_CHUNKED_BODIES=true`. See the [guide](https://daravel.dev/deployment.html#relic-http-engine-experimental).

## 1.30.0-rc.1

- Version number aligned with Daravel 1.30.0-rc.1; this package was not published at this version. See the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
