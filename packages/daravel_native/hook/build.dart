import 'package:daravel_native/src/hook/core_library.dart';
import 'package:hooks/hooks.dart';

/// Bundles Daravel's own native core (prototype) when the application asks
/// for it, in the pubspec.yaml of the application (of the workspace, in
/// one):
///
/// ```yaml
/// hooks:
///   user_defines:
///     daravel_native:
///       core: true                              # the released library, or
///       core_lib: path/to/libdaravel_native.so  # one built from native/
/// ```
///
/// Without either nothing is bundled and nothing fails: the core then
/// reports itself unavailable, and the server uses another engine.
Future<void> main(List<String> args) => build(args, buildCore);
