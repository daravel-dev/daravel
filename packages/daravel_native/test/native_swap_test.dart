@TestOn('!windows')
library;

import 'package:daravel_native/src/preflight.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/server/serve_swap_test.dart' as serve_swap;

/// Daravel's own test of the swap (`SIGHUP`, #447) on the native engine
/// (#762): two processes of two isolates each, swapped under load.
void main() {
  final unavailable = nativeUnavailableReason();
  if (unavailable != null) {
    test('the swap', () {}, skip: 'Not on this machine: $unavailable');
    return;
  }
  serve_swap.swapUnderLoad(
    p.join('test', 'fixtures', 'swap_server.dart'),
    environment: const {'DARAVEL_ENGINE': 'native'},
    compiled: false,
    banner: '(native engine, experimental)',
  );
}
