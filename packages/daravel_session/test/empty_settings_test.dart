import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

void main() {
  test('a SESSION_ setting that is empty or null is the default', () {
    final reads = <String, String Function(SessionConfig)>{
      'SESSION_DRIVER': (session) => session.driver,
      'SESSION_FILES': (session) => session.files,
      'SESSION_TABLE': (session) => session.table,
      'SESSION_COOKIE': (session) => session.cookie,
      'SESSION_PATH': (session) => session.path,
    };
    final unset = SessionConfig.fromEnv(Env.fromMap({}));
    for (final MapEntry(key: name, value: read) in reads.entries) {
      for (final blank in ['', '  ', 'null', '(null)']) {
        expect(
          read(SessionConfig.fromEnv(Env.fromMap({name: blank}))),
          read(unset),
          reason: '$name="$blank"',
        );
      }
    }
  });
}
