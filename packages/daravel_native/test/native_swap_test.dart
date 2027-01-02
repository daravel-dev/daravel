@TestOn('!windows')
// The program is built once: a minute or more on a busy machine.
@Timeout(Duration(minutes: 5))
library;

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/server/serve_swap_test.dart' as serve_swap;
import 'support/backend.dart';
import 'support/built_program.dart';

/// Daravel's own test of the swap (`SIGHUP`, #447) on the native engine
/// (#762): two processes of two isolates each, swapped under load.
void main() {
  final unavailable = backendUnavailable();
  if (unavailable != null) {
    test('the swap', () {}, skip: 'Not on this machine: $unavailable');
    return;
  }
  serve_swap.swapUnderLoad(
    p.join('test', 'fixtures', 'swap_server.dart'),
    environment: const {'DARAVEL_ENGINE': 'native'},
    build: builtProgram,
    banner: '(native engine, experimental)',
  );
}
