import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

/// Bundles Daravel's own native core (prototype) when the application names
/// a library built from `native/`:
///
/// ```yaml
/// hooks:
///   user_defines:
///     daravel_native:
///       core_lib: path/to/libdaravel_native.so
/// ```
///
/// Without it nothing is bundled and nothing fails: the core then reports
/// itself unavailable, and the server uses another engine.
Future<void> main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets) return;
  final library = input.userDefines.path('core_lib');
  if (library == null) return;
  output.dependencies.add(library);
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: 'src/core/bindings.dart',
      linkMode: DynamicLoadingBundled(),
      file: library,
    ),
  );
});
