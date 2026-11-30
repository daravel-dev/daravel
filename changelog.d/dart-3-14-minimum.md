### Changed

- The minimum Dart SDK is 3.14 (Flutter 3.50 ships it): every package's `environment: sdk` is `^3.14.0`, `dartisan new` writes that constraint, the repository pins Flutter 3.50.1 (Dart 3.14.0) in `.fvmrc`, and CI's oldest-SDK job runs Dart 3.14.0. The reason is Windows: up to Dart 3.13, each `dart run` and `dart test` deletes and copies the native libraries into the shared `.dart_tool/lib` again, so while a process started with `dart run` has the SQLite library loaded (the dev server, or the MCP server), every other `dart run` and `dart test` in the workspace fails with `PathAccessException: Cannot delete file ... sqlite3.dll` (#510). Dart 3.14.0 no longer does that (dart-lang/sdk#63933); measured on Windows with the starter application, beside a running `dart run bin/dartisan.dart serve` and beside `mcp:serve`: `dart run` and `dart test` fail on Dart 3.13.4 and pass on Dart 3.14.0.

### Upgrade notes

- Daravel now needs Dart 3.14 or later (Flutter 3.50 or later). On an older SDK `dart pub get` refuses the packages ("requires SDK version ^3.14.0"): upgrade the SDK first, and with it any pinned version (`.fvmrc`, a `dart:<version>` image tag in a `Dockerfile`, the `sdk:` of a CI job). The `environment: sdk` of an existing application may stay as it is.
