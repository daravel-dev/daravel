### Added

- Experimental: the build hook of `daravel_native` fetches the released library of Daravel's own native core, where there is one for the platform, once, and puts it into the bundle after a check of its SHA-256; another sum stops the build. A fetch that fails is a warning, the build goes on without the library, and the next one tries again. Under `hooks: user_defines: daravel_native:` in the root `pubspec.yaml` of an application, `core: true` makes a fetch that fails stop the build, `core: false` fetches nothing, and `core_lib:` takes a library of your own. The library is for Linux with glibc 2.28 or later and for macOS, needs nothing but the C library, and also runs in an image made `FROM scratch` with the `/runtime` of Dart's image.

### Upgrade notes

- A build of an application with `daravel_native` asks GitHub for the library of the native core once it is released, also when the server runs on `dart:io`. In a network that lets nothing out, each build and each `dart run` can wait for it, up to 5 seconds for the connection. `core: false` under `hooks: user_defines: daravel_native:` in the root `pubspec.yaml` ends that.
- New public names in `package:daravel/daravel.dart` and `package:daravel/foundation.dart`: `ClientSockets` and `RawSocketOpener` (experimental), through which a native engine opens the connections of the database and Redis clients. An application that has a class of one of these names from another package names the one it means with `hide` or a prefix.
