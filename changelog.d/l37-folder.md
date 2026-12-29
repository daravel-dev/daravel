### Added

- `listDirectory(directory)` gives the entries of a folder as `Directory.list()` does, in an isolate that may be ended meanwhile: with Dart before 3.15 on Linux and macOS, `Directory.list()` can crash the whole process then. An application needs it in isolates that it starts and ends itself, and for the two kinds of `Directory` named under Fixed.

### Upgrade notes

- `package:daravel/daravel.dart` and `foundation.dart` have two new names, `listDirectory` and `SafeDirectories`, and `ClientSockets` has a new getter, `overridden`. In the isolates that Daravel starts for the workers of a server, of the queues, of Horizon and of the compute pool, `IOOverrides.current` is a `SafeDirectories` on Linux and macOS with Dart before 3.15, unless the application sets overrides of its own: code that only asks whether there are any finds some. Upgrade all packages of Daravel together: an older `daravel_mysql` beside this core takes the sockets of `dart:io` in a worker isolate, also with the native engine.

### Fixed

- A worker isolate that was killed or crashed while it listed a folder could take the whole server with it on Linux and macOS (a segmentation fault, exit code 134), and every other worker too. It is an error of Dart 3.14, mended in 3.15, and it needed only a `Directory.list()` under way: in the file cache, the file sessions, the uploads left behind, a local disk of `Storage`, or in the application's own code, a job past its timeout for one. The framework reads folders in another way now, and in the isolates it starts `Directory.list()` of the application and of packages does too. Not covered there are a `Directory` that was made elsewhere and sent to the isolate (send the path, and make it in the task) and one of `Directory.fromRawPath`: `listDirectory` lists both safely.
