# Changelog

## 1.38.0

- Version aligned with Daravel 1.38.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.38.0/CHANGELOG.md#1380).

## 1.37.0

- Version aligned with Daravel 1.37.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.37.0/CHANGELOG.md#1370).

## 1.36.2

- Version aligned with Daravel 1.36.2; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.36.2/CHANGELOG.md#1362).

## 1.36.1

- Version aligned with Daravel 1.36.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.36.1/CHANGELOG.md#1361).

## 1.36.0

- Version aligned with Daravel 1.36.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.36.0/CHANGELOG.md#1360).

## 1.35.0

- Version aligned with Daravel 1.35.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.35.0/CHANGELOG.md#1350).

## 1.34.1

- Version aligned with Daravel 1.34.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.34.1/CHANGELOG.md#1341).

## 1.34.0

- Version aligned with Daravel 1.34.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.34.0/CHANGELOG.md#1340).

## 1.33.1

- Version aligned with Daravel 1.33.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.33.1/CHANGELOG.md#1331).

## 1.33.0

- Version aligned with Daravel 1.33.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.33.0/CHANGELOG.md#1330).

## 1.32.1

- Version aligned with Daravel 1.32.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.32.1/CHANGELOG.md#1321).

## 1.32.0

- Version aligned with Daravel 1.32.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.32.0/CHANGELOG.md#1320).

## 1.31.0

- First release, experimental: a native HTTP engine for Daravel (`withNativeEngine()`, then `DARAVEL_ENGINE=native`), with `dart:io` as the fallback where the native library cannot run. Run it only behind a reverse proxy that frames request bodies again; chunked request bodies are refused with `411` unless `HTTP_NATIVE_CHUNKED_BODIES=true`. WebSockets are not served by it. It needs glibc 2.28 or later on Linux (no musl), and AVX and AES on x64. Its library is that of Serverpod's `relic_native`. See the [guide](https://daravel.dev/deployment.html#native-http-engine-experimental).

## 1.30.0

- Version number aligned with Daravel 1.30.0; this package was not published at this version. See the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
