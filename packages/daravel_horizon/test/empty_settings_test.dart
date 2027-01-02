import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:test/test.dart';

void main() {
  test('an empty HORIZON_PATH is the default one, and / is the root', () {
    String path(String value) =>
        HorizonConfig.fromEnv(Env.fromMap({'HORIZON_PATH': value})).path;
    for (final blank in ['', '  ', 'null', '(null)']) {
      expect(path(blank), '/horizon', reason: '"$blank"');
    }
    expect(path('/'), '/');
  });
}
