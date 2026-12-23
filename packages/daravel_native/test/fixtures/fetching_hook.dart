import 'package:daravel_native/src/hook/core_library.dart';
import 'package:daravel_native/src/hook/core_release.dart';
import 'package:hooks/hooks.dart';

/// The build hook with other pins. Its arguments: the URL, the sum, the
/// milliseconds of a fetch, and `--config=`.
Future<void> main(List<String> args) => build(
  args.skip(3).toList(),
  (input, output) => buildCore(
    input,
    output,
    pins: CorePins(version: '9.9.9', sums: {'linux-x64': args[1]}),
    source: Uri.parse(args[0]),
    timeout: Duration(milliseconds: int.parse(args[2])),
  ),
);
