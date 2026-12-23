import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

String _keyOf(List<int> bytes) => 'base64:${base64.encode(bytes)}';

final String _zeros = _keyOf(List<int>.filled(32, 0));
final String _sevens = _keyOf(List<int>.filled(32, 7));

/// Two different bytes are enough to be no placeholder of this kind.
final String _almost = _keyOf([...List<int>.filled(31, 7), 8]);
final String _key = _keyOf(List<int>.generate(32, (i) => i));
final String _other = _keyOf(List<int>.generate(32, (i) => 255 - i));

List<ConfigIssue> _issues(Map<String, String> values) {
  final env = Env.fromMap(values);
  return ConfigValidator().validate(
    env,
    ConfigRepository()..register(AppConfig.fromEnv(env)),
  );
}

Application _app(Map<String, String> env) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'DB_DATABASE': ':memory:', ...env})
        .create();

void main() {
  tearDown(() => Container.setRoot(null));

  group('an APP_KEY of 32 equal bytes', () {
    for (final appEnv in ['production', 'local', 'staging']) {
      for (final (name, key) in [('zeros', _zeros), ('sevens', _sevens)]) {
        test('does not boot with APP_ENV=$appEnv ($name)', () async {
          final app = _app({'APP_ENV': appEnv, 'APP_KEY': key});
          addTearDown(app.shutdown);
          await expectLater(
            app.boot(),
            throwsA(
              isA<ConfigException>().having(
                (e) => e.message,
                'message',
                allOf(
                  contains('APP_KEY'),
                  contains('dartisan key:generate --force'),
                  contains('APP_PREVIOUS_KEYS'),
                  isNot(contains(key.substring(7))),
                ),
              ),
            ),
          );
        });
      }
    }

    test('boots with APP_ENV=testing, with a warning', () async {
      final values = {'APP_ENV': 'testing', 'APP_KEY': _sevens};
      final issue = _issues(values).single;
      expect(issue.isError, isFalse);
      expect(issue.message, contains('APP_KEY'));
      final app = _app(values);
      await app.boot();
      await app.shutdown();
    });
  });

  test('any other key boots without an issue', () async {
    for (final key in [_almost, _key]) {
      final values = {'APP_ENV': 'production', 'APP_KEY': key};
      expect(_issues(values), isEmpty);
      final app = _app(values);
      await app.boot();
      await app.shutdown();
    }
  });

  group('APP_PREVIOUS_KEYS with a key of 32 equal bytes', () {
    test('boots, still decrypts, and warns by position', () async {
      for (final previous in [_zeros, _sevens]) {
        final written = await Encrypter.fromAppKey(previous).encrypt('kept');
        final values = {
          'APP_ENV': 'production',
          'APP_KEY': _key,
          'APP_PREVIOUS_KEYS': '$_other, ,$previous',
        };
        final issue = _issues(values).single;
        expect(issue.isError, isFalse);
        expect(issue.message, startsWith('APP_PREVIOUS_KEYS: key 3 '));
        expect(issue.message, isNot(contains(previous.substring(7))));

        final app = _app(values);
        await app.boot();
        await app.run(() async {
          expect(await Crypt.decrypt<Object?>(written), 'kept');
        });
        await app.shutdown();
      }
    });

    test('other previous keys, also malformed ones, are not its concern', () {
      expect(
        _issues({
          'APP_ENV': 'production',
          'APP_KEY': _key,
          'APP_PREVIOUS_KEYS': '$_other,$_almost,base64:!!,base64:,short',
        }),
        isEmpty,
      );
    });
  });
}
