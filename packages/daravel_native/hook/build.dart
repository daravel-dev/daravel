import 'package:daravel_native/src/hook/core_library.dart';
import 'package:hooks/hooks.dart';

/// Bundles Daravel's own native core (experimental): the released library of
/// the platform, which it fetches once, where there is one. The pubspec.yaml
/// of the application (of the workspace, in one) can say otherwise:
///
/// ```yaml
/// hooks:
///   user_defines:
///     daravel_native:
///       core: true                              # or the build stops
///       # core: false                           # none, nothing is fetched
///       # core_lib: path/to/libdaravel_native.so  # one built from native/
/// ```
///
/// Without any of them a fetch that fails is a warning, and the server then
/// uses the other library of the engine.
Future<void> main(List<String> args) => build(args, buildCore);
