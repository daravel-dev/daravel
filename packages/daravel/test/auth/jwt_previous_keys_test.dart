import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `APP_KEY` values as `key:generate` writes them.
String appKeyOf(List<int> bytes) => 'base64:${base64.encode(bytes)}';
final String keyA = appKeyOf(List<int>.filled(32, 7));
final String keyB = appKeyOf(List<int>.filled(32, 9));
final String keyC = appKeyOf(List<int>.filled(32, 11));
final String zeroKey = appKeyOf(List<int>.filled(32, 0));

/// 32 bytes of which only the first [kept] are not zero.
List<int> mostlyZero(int kept) => [
  for (var i = 0; i < 32; i++) i < kept ? i + 1 : 0,
];

const String secretA = 'first-jwt-secret-of-at-least-32-bytes';
const String secretB = 'second-jwt-secret-of-at-least-32-bytes';

String _segment(Object json) =>
    base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');

/// An HS256 token signed with [key] by hand, as anybody can sign one.
String forge(List<int> key, {String sub = '1', String? kid}) {
  final header = _segment({'alg': 'HS256', 'typ': 'JWT', 'kid': ?kid});
  final exp = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000 + 600;
  final payload = _segment({'sub': sub, 'exp': exp});
  final mac = Hmac(sha256, key).convert(utf8.encode('$header.$payload'));
  return '$header.$payload.${base64Url.encode(mac.bytes).replaceAll('=', '')}';
}

void main() {
  group('HmacJwtKey', () {
    test('refuses a secret that is all zero bytes', () {
      // HMAC pads a key with zero bytes up to its block, so these are the
      // empty key, which anybody has.
      expect(() => HmacJwtKey(List<int>.filled(32, 0)), throwsArgumentError);
      expect(() => HmacJwtKey(const [0]), throwsArgumentError);
      expect(() => HmacJwtKey.fromString('\u0000' * 40), throwsArgumentError);
      expect(() => JwtCodec.hs256('\u0000' * 32), throwsArgumentError);
    });

    test('takes a secret with a byte that is not zero', () {
      expect(HmacJwtKey(mostlyZero(1)).secret, hasLength(32));
      expect(HmacJwtKey(const [0, 1]).secret, [0, 1]);
      expect(HmacJwtKey.fromString('x').secret, hasLength(1));
    });
  });

  group('JwtCodec previousKeys', () {
    final current = HmacJwtKey(utf8.encode(secretB), kid: 'new');
    final old = HmacJwtKey(utf8.encode(secretA));

    test('verify, and never sign', () async {
      final codec = JwtCodec(keys: [current], previousKeys: [old]);
      expect(codec.previousKeys, [old]);
      final before = await JwtCodec(keys: [old]).sign({'sub': '1'});
      expect((await codec.verify(before)).subject, '1');

      final fresh = await codec.sign({'sub': '2'});
      expect(JwtCodec.decodeUnverified(fresh).header['kid'], 'new');
      expect(
        (await JwtCodec(keys: [current]).verify(fresh)).subject,
        '2',
        reason: 'signed with the current key',
      );
      await expectLater(
        JwtCodec(keys: [old]).verify(fresh),
        throwsA(isA<JwtException>()),
      );
    });

    test('a previous key without a kid verifies a token whatever its kid '
        'says', () async {
      final codec = JwtCodec(keys: [current], previousKeys: [old]);
      for (final kid in [null, 'new', 'old', 'anything']) {
        final token = forge(utf8.encode(secretA), kid: kid);
        expect((await codec.verify(token)).subject, '1', reason: '$kid');
      }
      // Without it, a token whose kid no key has is refused as before.
      await expectLater(
        JwtCodec(keys: [current]).verify(forge(utf8.encode(secretA))),
        throwsA(isA<JwtException>()),
      );
      await expectLater(
        JwtCodec(keys: [current])
            .verify(forge(utf8.encode(secretA), kid: 'old')),
        throwsA(
          isA<JwtException>().having(
            (e) => e.message,
            'message',
            'No key matches the token.',
          ),
        ),
      );
    });

    test('a previous key with a kid verifies the tokens of that kid, and '
        'those without one', () async {
      final named = HmacJwtKey(utf8.encode(secretA), kid: 'old');
      final codec = JwtCodec(keys: [current], previousKeys: [named]);
      for (final kid in [null, 'old']) {
        final token = forge(utf8.encode(secretA), kid: kid);
        expect((await codec.verify(token)).subject, '1', reason: '$kid');
      }
      for (final kid in ['new', 'other']) {
        await expectLater(
          codec.verify(forge(utf8.encode(secretA), kid: kid)),
          throwsA(isA<JwtException>()),
          reason: kid,
        );
      }
    });

    test('a previous key of another algorithm is not tried', () async {
      final codec = JwtCodec(
        keys: [await Ed25519JwtKey.generate()],
        previousKeys: [await Ed25519JwtKey.generate()],
      );
      final token = forge(utf8.encode(secretA));
      await expectLater(
        codec.verify(token),
        throwsA(
          isA<JwtException>().having(
            (e) => e.message,
            'message',
            'No key matches the token.',
          ),
        ),
      );
    });
  });

  group('the application', () {
    Future<Application> boot(Map<String, String> env, {Directory? logs}) async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': keyC,
            if (logs != null) ...{
              'LOG_CHANNEL': 'daily',
              'LOG_PATH': logs.path,
            },
            ...env,
          })
          .withAuth((auth) => auth.jwt<_User>('jwt', _Users()))
          .create();
      await app.boot();
      // With logs, the test shuts the application down to read them.
      if (logs == null) {
        addTearDown(app.shutdown);
      }
      return app;
    }

    Future<T> inRequest<T>(
      Application app,
      Future<T> Function() body, {
      String? bearer,
    }) => app.run(
      () => Container.current.runScoped('request', (scope) {
        scope.put<Request>(
          Request.fake(
            headers: {if (bearer != null) 'authorization': 'Bearer $bearer'},
          ),
        );
        return body();
      }),
    );

    Future<String> issue(Application app, [int id = 1]) =>
        inRequest(app, () => Auth.issueJwt(_User(id)));

    Future<Object?> userOf(Application app, String token) async =>
        (await inRequest(
          app,
          () => Auth.guard('jwt').user(),
          bearer: token,
        ))?.authIdentifier;

    String logsOf(Directory logs) => [
      for (final file in logs.listSync(recursive: true).whereType<File>())
        file.readAsStringSync(),
    ].join();

    Directory tempLogs() {
      final logs = Directory.systemTemp.createTempSync('jwt-keys-');
      addTearDown(() => logs.deleteSync(recursive: true));
      return logs;
    }

    test('a token signed with the previous APP_KEY verifies while the key '
        'is in JWT_PREVIOUS_SECRETS', () async {
      final before = await boot({'APP_KEY': keyA});
      final old = await issue(before, 7);
      expect(await userOf(before, old), 7);

      final rotated = await boot({
        'APP_KEY': keyB,
        'APP_PREVIOUS_KEYS': keyA,
        'JWT_PREVIOUS_SECRETS': '$keyC,$keyA',
      });
      expect(await userOf(rotated, old), 7);
      // Listed as written, the old APP_KEY gives the bytes it signed with.
      final previous = await rotated.run(
        () async => Auth.jwtGuard('jwt').codec.previousKeys,
      );
      expect(
        [for (final key in previous) (key as HmacJwtKey).secret],
        [List<int>.filled(32, 11), List<int>.filled(32, 7)],
      );
      final fresh = await issue(rotated, 8);
      expect(await userOf(rotated, fresh), 8);
      // Signed with the new key: the old one alone does not verify it.
      expect(await userOf(before, fresh), isNull);
      final onlyB = await boot({'APP_KEY': keyB});
      expect(await userOf(onlyB, fresh), 8);
      // Removed from the list, the old key verifies nothing.
      expect(await userOf(onlyB, old), isNull);
    });

    test('a token signed with the previous JWT_SECRET verifies while the '
        'secret is in JWT_PREVIOUS_SECRETS', () async {
      final before = await boot({'JWT_SECRET': secretA});
      final old = await issue(before, 3);

      final rotated = await boot({
        'JWT_SECRET': secretB,
        'JWT_PREVIOUS_SECRETS': ' $secretA , ',
      });
      expect(await userOf(rotated, old), 3);
      final fresh = await issue(rotated, 4);
      expect(await userOf(rotated, fresh), 4);
      expect(await userOf(before, fresh), isNull);

      final onlyB = await boot({'JWT_SECRET': secretB});
      expect(await userOf(onlyB, fresh), 4);
      expect(await userOf(onlyB, old), isNull);
    });

    test('a JWT guard on APP_KEY moves to a JWT_SECRET of its own', () async {
      final before = await boot({'APP_KEY': keyA});
      final old = await issue(before);
      final moved = await boot({
        'APP_KEY': keyA,
        'JWT_SECRET': secretB,
        'JWT_PREVIOUS_SECRETS': keyA,
      });
      expect(await userOf(moved, old), 1);
    });

    test('an old APP_KEY only in APP_PREVIOUS_KEYS verifies no token, and '
        'draws no JWT warning', () async {
      final logs = tempLogs();
      final before = await boot({'APP_KEY': keyA});
      final old = await issue(before);
      final forged = forge(base64.decode(keyA.substring(7)), sub: '666');

      // Kept for Crypt and signed URLs only, as before 1.29.
      final rotated = await boot({
        'APP_KEY': keyB,
        'APP_PREVIOUS_KEYS': '$keyA,$zeroKey',
      }, logs: logs);
      expect(await userOf(rotated, old), isNull);
      expect(await userOf(rotated, forged), isNull);
      expect(
        await rotated.run(() async => Auth.jwtGuard('jwt').codec.previousKeys),
        isEmpty,
      );
      await rotated.shutdown();
      expect(logsOf(logs), isNot(contains('JWT guards')));

      final withSecret = await boot({
        'JWT_SECRET': secretB,
        'APP_PREVIOUS_KEYS': keyA,
      });
      expect(await userOf(withSecret, old), isNull);
    });

    test('JWT_PREVIOUS_SECRETS serves a guard on APP_KEY with old JWT '
        'secrets too, without a warning', () async {
      final logs = tempLogs();
      final onSecret = await boot({'JWT_SECRET': secretA});
      final old = await issue(onSecret, 5);
      final back = await boot({
        'APP_KEY': keyB,
        'JWT_PREVIOUS_SECRETS': secretA,
      }, logs: logs);
      expect(await userOf(back, old), 5);
      await back.shutdown();
      expect(logsOf(logs), isNot(contains('JWT_PREVIOUS_SECRETS')));
    });

    group('with JWT_KID', () {
      // [before, after]: the kid the old tokens carry, and the new one.
      for (final (before, after) in [
        ('k1', 'k1'),
        ('k1', 'k2'),
        (null, 'k2'),
        ('k1', null),
        (null, null),
      ]) {
        test('$before then $after: the old token verifies with the previous '
            'key, and not without it', () async {
          final old = await issue(
            await boot({'APP_KEY': keyA, 'JWT_KID': ?before}),
          );
          expect(JwtCodec.decodeUnverified(old).header['kid'], before);

          final rotated = await boot({
            'APP_KEY': keyB,
            'JWT_PREVIOUS_SECRETS': keyA,
            'JWT_KID': ?after,
          });
          expect(await userOf(rotated, old), 1);
          final fresh = await issue(rotated, 2);
          expect(JwtCodec.decodeUnverified(fresh).header['kid'], after);
          expect(await userOf(rotated, fresh), 2);

          final forgotten = await boot({'APP_KEY': keyB, 'JWT_KID': ?after});
          expect(await userOf(forgotten, old), isNull);
          expect(await userOf(forgotten, fresh), 2);
        });
      }
    });

    test('a weak base64: entry is skipped on APP_KEY, and boot names its '
        'position, never its value', () async {
      final logs = tempLogs();
      final before = await boot({'APP_KEY': keyA});
      final old = await issue(before);
      final short = appKeyOf(List<int>.generate(31, (i) => i + 1));
      final app = await boot({
        'APP_KEY': keyB,
        'JWT_PREVIOUS_SECRETS': [
          'base64:!!bad', // 1: malformed base64
          '', // 2: blank, skipped silently
          zeroKey, // 3: all zero bytes
          appKeyOf(mostlyZero(15)), // 4: 15 bytes once zeros are removed
          short, // 5: 31 bytes
          keyA, // 6: a key
          appKeyOf(mostlyZero(16)), // 7: 16 bytes are enough
        ].join(','),
      }, logs: logs);
      expect(await userOf(app, old), 1);
      expect(await userOf(app, forge(mostlyZero(16))), 1);
      for (final key in [
        const <int>[],
        mostlyZero(15),
        List<int>.generate(31, (i) => i + 1),
      ]) {
        expect(await userOf(app, forge(key)), isNull, reason: '$key');
        expect(await userOf(app, forge(key, kid: 'x')), isNull);
      }
      await app.shutdown();
      final written = logsOf(logs);
      for (final position in [1, 3, 4, 5]) {
        expect(
          written,
          contains(
            'Config: JWT_PREVIOUS_SECRETS: secret $position is not a secret '
            'JWT guards accept',
          ),
        );
      }
      for (final position in [2, 6, 7]) {
        expect(
          written,
          isNot(contains('JWT_PREVIOUS_SECRETS: secret $position ')),
        );
      }
      for (final value in ['!!bad', zeroKey, short]) {
        expect(written, isNot(contains(value)));
      }
    });

    test('a weak JWT_PREVIOUS_SECRETS entry is skipped, and boot names its '
        'position, never its value', () async {
      final logs = tempLogs();
      final app = await boot({
        'JWT_SECRET': secretB,
        'JWT_PREVIOUS_SECRETS': [
          'too-short-a-secret', // 1
          zeroKey, // 2
          '\u0001${'\u0000' * 40}', // 3: one byte once zeros are removed
          'base64:%%%', // 4
          ' ', // 5: blank
          secretA, // 6
        ].join(','),
      }, logs: logs);
      expect(await userOf(app, forge(utf8.encode(secretA))), 1);
      expect(await userOf(app, forge(const <int>[])), isNull);
      expect(await userOf(app, forge(const [1])), isNull);
      expect(
        await userOf(app, forge(utf8.encode('too-short-a-secret'))),
        isNull,
      );
      await app.shutdown();
      final written = logsOf(logs);
      for (final position in [1, 2, 3, 4]) {
        expect(
          'Config: JWT_PREVIOUS_SECRETS: secret $position is not a secret '
                  'JWT guards accept'
              .allMatches(written),
          hasLength(1),
          reason: '$position',
        );
      }
      for (final position in [5, 6]) {
        expect(
          written,
          isNot(contains('JWT_PREVIOUS_SECRETS: secret $position ')),
        );
      }
      for (final value in ['too-short-a-secret', zeroKey, '%%%']) {
        expect(written, isNot(contains(value)));
      }
    });

    test('two JWT guards warn once about a skipped key', () async {
      final logs = tempLogs();
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': keyB,
            'JWT_PREVIOUS_SECRETS': zeroKey,
            'LOG_CHANNEL': 'daily',
            'LOG_PATH': logs.path,
          })
          .withAuth(
            (auth) => auth
              ..jwt<_User>('jwt', _Users())
              ..jwt<_User>('other', _Users()),
          )
          .create();
      await app.boot();
      await app.shutdown();
      expect(
        'JWT_PREVIOUS_SECRETS: secret 1 is not a secret JWT guards accept'
            .allMatches(logsOf(logs)),
        hasLength(1),
      );
    });

    group('a current secret HMAC takes for the empty key', () {
      Future<void> refused(Map<String, String> env, String variable) async {
        final app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'APP_KEY': keyC,
              ...env,
            })
            .withAuth((auth) => auth.jwt<_User>('jwt', _Users()))
            .create();
        await expectLater(
          app.boot(),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              startsWith(
                '$variable must keep at least 16 bytes once its trailing '
                'zero bytes are removed',
              ),
            ),
          ),
        );
      }

      test('an all-zero APP_KEY stops the boot', () async {
        await refused({'APP_KEY': zeroKey}, 'APP_KEY');
      });

      test('an all-zero or mostly-zero JWT_SECRET stops the boot', () async {
        await refused({'JWT_SECRET': zeroKey}, 'JWT_SECRET');
        await refused({'JWT_SECRET': '\u0000' * 40}, 'JWT_SECRET');
        await refused({'JWT_SECRET': appKeyOf(mostlyZero(15))}, 'JWT_SECRET');
        await refused({
          'JWT_SECRET': appKeyOf([...mostlyZero(15), ...List.filled(32, 0)]),
        }, 'JWT_SECRET');
      });

      test('16 bytes once the zeros are removed are enough', () async {
        final app = await boot({'JWT_SECRET': appKeyOf(mostlyZero(16))});
        final token = await issue(app);
        expect(await userOf(app, token), 1);
      });

      test('an all-zero APP_KEY is no matter with a JWT_SECRET', () async {
        final app = await boot({'APP_KEY': zeroKey, 'JWT_SECRET': secretA});
        expect(await userOf(app, await issue(app)), 1);
        expect(await userOf(app, forge(const <int>[])), isNull);
      });
    });
  });
}

final class _User implements Authenticatable {
  const _User(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

final class _Users implements UserProvider<_User> {
  @override
  Future<_User?> retrieveById(Object id) async => _User(id);

  @override
  Future<_User?> retrieveByCredentials(
    Map<String, Object?> credentials,
  ) async => null;

  @override
  Future<bool> validateCredentials(
    _User user,
    Map<String, Object?> credentials,
  ) async => false;

  @override
  Future<_User?> retrieveByToken(Object id, String token) async => null;

  @override
  Future<void> updateRememberToken(_User user, String token) async {}

  @override
  Future<void> rehashPasswordIfRequired(
    _User user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) async {}

  @override
  String get morphClass => 'users';
}
