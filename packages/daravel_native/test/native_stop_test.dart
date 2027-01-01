@TestOn('!windows')
// The programs are built once each: a minute or more on a busy machine.
@Timeout(Duration(minutes: 5))
library;

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/server/serve_boot_stop_test.dart' as boot_stop;
import '../../daravel/test/server/stop_held_test.dart' as held;
import 'support/backend.dart';
import 'support/built_program.dart';

/// Daravel's own tests of a stop on the native engine (#762), whose library
/// has threads of its own: the process ends, whatever the application left
/// behind and also while it still boots.
void main() {
  if (backendUnavailable() case final reason?) {
    test('a stop', () {}, skip: 'Not on this machine: $reason');
    return;
  }
  const native = {'DARAVEL_ENGINE': 'native'};
  group('something is left:', () {
    held.stopHeld(
      p.join('test', 'fixtures', 'held_server.dart'),
      environment: native,
      build: builtProgram,
      banner: 'native engine, experimental',
    );
  });
  // On one system: nothing listens yet, so the engine has little part in it.
  group('while it boots:', testOn: 'linux', () {
    boot_stop.stopWhileBooting(
      p.join('test', 'fixtures', 'boot_stop_server.dart'),
      environment: native,
      build: builtProgram,
    );
  });
}
