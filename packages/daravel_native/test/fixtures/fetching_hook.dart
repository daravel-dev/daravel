import 'package:daravel_native/src/hook/core_library.dart';
import 'package:hooks/hooks.dart';

/// The build hook with other pins: `<url> <sum> --config=<input.json>`.
Future<void> main(List<String> args) => build(
  args.skip(2).toList(),
  (input, output) => buildCore(
    input,
    output,
    pins: CorePins(version: '9.9.9', sums: {'linux-x64': args[1]}),
    source: Uri.parse(args[0]),
  ),
);
