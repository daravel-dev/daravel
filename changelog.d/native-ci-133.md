### Added

- Experimental: `core: true` under `hooks: user_defines: daravel_native:` in the root `pubspec.yaml` of an application lets `dart build cli` fetch the released library of Daravel's own native core and put it into the bundle, after a check of its SHA-256; `core_lib:` takes a library of your own instead. The library is for Linux with glibc 2.28 or later and for macOS, needs nothing but the C library, and also runs in an image made `FROM scratch` with the `/runtime` of Dart's image. No version of the core has been released yet, so `core: true` adds nothing until one is. A server with `HTTP_NATIVE_BACKEND=core` and no library says at its start, and `dartisan doctor` too, whether the platform has no released library or the build did not ask for it.

### Upgrade notes

- New public names in `package:daravel/daravel.dart` and `package:daravel/foundation.dart`: `ClientSockets` and `RawSocketOpener` (experimental), through which a native engine opens the connections of the database and Redis clients. An application that has a class of one of these names from another package names the one it means with `hide` or a prefix.
