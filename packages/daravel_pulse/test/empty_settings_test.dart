import 'package:daravel/daravel.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:test/test.dart';

void main() {
  test('an empty PULSE_PATH is the default one, and / is the root', () {
    String path(String value) =>
        PulseConfig.fromEnv(Env.fromMap({'PULSE_PATH': value})).path;
    for (final blank in ['', '  ', 'null', '(null)']) {
      expect(path(blank), '/pulse', reason: '"$blank"');
    }
    expect(path('/'), '/');
  });
}
