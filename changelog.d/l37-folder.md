### Added

- `listDirectory(directory)` gives the entries of a folder as `Directory.list()` does, in an isolate that may be ended meanwhile: with Dart before 3.15 on Linux and macOS, `Directory.list()` can crash the whole process then. Only an application that starts and ends isolates of its own needs it.

### Upgrade notes

- `package:daravel/daravel.dart` and `foundation.dart` have two new names, `listDirectory` and `SafeDirectories`. In the isolates that Daravel starts for the workers of a server, of the queues, of Horizon and of the compute pool, `IOOverrides.current` is a `SafeDirectories` on Linux and macOS with Dart before 3.15, unless the application sets overrides of its own: code that only asks whether there are any finds some.

### Fixed

- A worker isolate that was killed or crashed while it listed a folder could take the whole server with it on Linux and macOS (a segmentation fault, exit code 134), and every other worker too. It is an error of Dart 3.14, mended in 3.15, and it needed only a `Directory.list()` under way: in the file cache, the file sessions, the uploads left behind, a local disk of `Storage`, or in the application's own code, a job past its timeout for one. The framework reads folders in another way now, and in the isolates it starts `Directory.list()` of the application and of packages does too.
