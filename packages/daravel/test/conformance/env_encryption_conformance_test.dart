@Tags(['conformance'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `fixtures/laravel_env_encrypted.json` was produced by Laravel 12.70.1's
/// own code (`Illuminate\Encryption\Encrypter::encrypt` and
/// `EnvironmentEncryptCommand::encryptReadableFormat`), i.e. exactly what
/// `php artisan env:encrypt [--readable]` writes, with the key below.
const String laravelKey = 'base64:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';

void main() {
  final fixture = jsonDecode(
    File('test/conformance/fixtures/laravel_env_encrypted.json')
        .readAsStringSync(),
  ) as Map<String, Object?>;
  final contents = fixture['contents']! as String;
  final encrypter = EnvironmentEncrypter(laravelKey);

  test('decrypts php artisan env:encrypt output byte for byte', () async {
    expect(fixture['laravel'], startsWith('12.'));
    expect(await encrypter.decrypt(fixture['default']! as String), contents);
  });

  test('decrypts the --readable format like env:decrypt', () async {
    // Laravel drops comments and blank lines and keeps raw values.
    expect(
      await encrypter.decrypt(fixture['readable']! as String),
      'APP_NAME="Daravel Fixture"\n'
      'APP_KEY=base64:abc==\n'
      "DB_PASSWORD='s3cr3t é'\n"
      'MULTI="line one\nline two"\n',
    );
  });

  test('its own output round-trips in both formats and both ciphers', () async {
    for (final cipher in EncryptionCipher.values) {
      final own = EnvironmentEncrypter(laravelKey, cipher: cipher);
      final whole = await own.encrypt(contents);
      expect(EnvironmentEncrypter.appearsEncrypted(whole), isTrue);
      expect(await own.decrypt(whole), contents);
      final readable = await own.encrypt(contents, readable: true);
      expect(readable, startsWith('APP_NAME=ey'));
      expect(Env.parse(await own.decrypt(readable)), Env.parse(contents));
    }
  });

  test('a private key of several lines comes back whole', () async {
    const pem =
        'KEY="-----BEGIN KEY-----\nMIIB==\nabc=\n-----END KEY-----"\nB=2\n';
    final readable = await encrypter.encrypt(pem, readable: true);
    expect(await encrypter.decrypt(readable), pem);
  });

  test(
    '--readable: a quote behind the end of a value opens no other',
    () async {
      for (final env in [
        'A="x" # "\nB="first\nsecond"\n',
        'A="x\ny" # "\nB="first\nsecond"\n',
        // The backslash before the last quote is itself escaped.
        'A="C:\\\\"\nB="first\nsecond"\n',
        'A="say \\"hi"\nB="first\nsecond"\n',
        'A="say \\"hi\n\\"there"\nB=2\n',
      ]) {
        final readable = await encrypter.encrypt(env, readable: true);
        expect(await encrypter.decrypt(readable), env);
        expect(Env.parse(await encrypter.decrypt(readable)), Env.parse(env));
      }
    },
  );

  test('a raw 32-character key works as in Laravel', () async {
    final raw = EnvironmentEncrypter('0123456789abcdef0123456789abcdef');
    expect(await raw.decrypt(await raw.encrypt('A=1\n')), 'A=1\n');
  });

  test('a wrong key fails loudly', () async {
    final other = EnvironmentEncrypter(Encrypter.generateKey());
    await expectLater(
      other.decrypt(fixture['default']! as String),
      throwsA(isA<DecryptException>()),
    );
  });

  group('a damaged file is refused', () {
    final whole = (fixture['default']! as String).trim();
    final readable = fixture['readable']! as String;

    test('the whole-file format, wherever it was cut', () async {
      for (var length = 0; length < whole.length; length++) {
        await expectLater(
          encrypter.decrypt(whole.substring(0, length)),
          throwsA(isA<DecryptException>()),
          reason: 'the first $length characters',
        );
      }
    });

    test('a file without a variable', () async {
      for (final contents in ['', ' \n\n', '# a comment\n', 'text\n']) {
        await expectLater(
          encrypter.decrypt(contents),
          throwsA(isA<DecryptException>()),
          reason: contents,
        );
      }
    });

    test('a line of the readable format without its payload', () async {
      final lines = readable.trim().split('\n');
      for (final damaged in [
        [...lines, 'EXTRA'],
        [...lines, 'EXTRA='],
        [lines.first.split('=').first, ...lines.skip(1)],
      ]) {
        await expectLater(
          encrypter.decrypt(damaged.join('\n')),
          throwsA(isA<DecryptException>()),
        );
      }
      // Comments and blank lines are no damage, as in Laravel.
      expect(
        await encrypter.decrypt('# ours\n\n$readable\n'),
        await encrypter.decrypt(readable),
      );
    });

    test('an environment that is empty stays readable', () async {
      expect(await encrypter.decrypt(await encrypter.encrypt('')), '');
    });
  });

  group('Env.load decrypts in memory', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('daravel_env_enc'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<Env> load(Map<String, String> overrides) => Env.load(
      basePath: dir.path,
      includePlatform: false,
      overrides: overrides,
      decrypt: (payload, key) => EnvironmentEncrypter(key).decrypt(payload),
    );

    test('reads .env.encrypted with LARAVEL_ENV_ENCRYPTION_KEY', () async {
      File(p.join(dir.path, '.env.encrypted'))
          .writeAsStringSync(fixture['default']! as String);
      final env = await load({'LARAVEL_ENV_ENCRYPTION_KEY': laravelKey});
      expect(env.string('APP_NAME'), 'Daravel Fixture');
      expect(env.string('DB_PASSWORD'), 's3cr3t é');
      expect(env.string('MULTI'), 'line one\nline two');
      expect(dir.listSync().map((f) => p.basename(f.path)), [
        '.env.encrypted',
      ], reason: 'nothing is written to disk');
    });

    test('the APP_ENV overlay and plain files layer as usual', () async {
      File(p.join(dir.path, '.env')).writeAsStringSync('A=plain\nB=plain\n');
      final own = EnvironmentEncrypter(laravelKey);
      File(p.join(dir.path, '.env.production.encrypted'))
          .writeAsStringSync(await own.encrypt('B=secret\n', readable: true));
      final env = await load({
        'APP_ENV': 'production',
        'DARAVEL_ENV_ENCRYPTION_KEY': laravelKey,
      });
      expect(env.string('A'), 'plain');
      expect(env.string('B'), 'secret');
    });

    test('without a key the encrypted file is ignored', () async {
      File(p.join(dir.path, '.env.encrypted'))
          .writeAsStringSync(fixture['default']! as String);
      expect((await load(const {})).maybeString('APP_NAME'), isNull);
    });

    test('a damaged file stops the boot too', () async {
      File(p.join(dir.path, '.env')).writeAsStringSync('A=plain\n');
      for (final contents in ['', 'eyJpdiI6I']) {
        File(p.join(dir.path, '.env.encrypted')).writeAsStringSync(contents);
        await expectLater(
          load({'DARAVEL_ENV_ENCRYPTION_KEY': laravelKey}),
          throwsA(isA<EnvException>()),
        );
      }
    });

    test('a wrong key stops the boot with a clear error', () async {
      File(p.join(dir.path, '.env.encrypted'))
          .writeAsStringSync(fixture['default']! as String);
      await expectLater(
        load({'DARAVEL_ENV_ENCRYPTION_KEY': Encrypter.generateKey()}),
        throwsA(
          isA<EnvException>().having(
            (e) => e.message,
            'message',
            contains('Could not decrypt .env.encrypted'),
          ),
        ),
      );
    });
  });
}
