import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  HashConfig config(HashDriver driver, {bool verify = true}) => HashConfig(
    driver: driver,
    bcryptRounds: 4,
    argonMemory: 1024,
    argonTime: 1,
    pbkdf2Iterations: 1000,
    verify: verify,
  );

  for (final driver in HashDriver.values) {
    test('${driver.name}: make/check/info/needsRehash', () async {
      final hash = HashManager(config(driver));
      final hashed = await hash.make('secret-123');
      expect(hashed, isNot(contains('secret-123')));
      expect(hash.info(hashed).driver, driver);
      expect(hash.isHashed(hashed), isTrue);
      expect(await hash.check('secret-123', hashed), isTrue);
      expect(await hash.check('wrong', hashed), isFalse);
      expect(hash.needsRehash(hashed), isFalse);
      // Two hashes of the same input differ (random salt).
      expect(await hash.make('secret-123'), isNot(hashed));
    });
  }

  test('PHC / bcrypt prefixes are parsed with their cost parameters', () {
    final hash = HashManager(config(HashDriver.argon2id));
    expect(
      hash
          .info(
            r'$argon2id$v=19$m=65536,t=3,p=1$c2FsdHNhbHRzYWx0c2FsdA$aGFzaGhhc2hoYXNoaGFzaA',
          )
          .options,
      {'memory': 65536, 'time': 3, 'threads': 1},
    );
    expect(
      hash
          .info(r'$2y$12$92IXUNpkjO0rOQ5byMi.Ye4oKoEa3Ro9llC/.og/at2.uheWG/igi')
          .options,
      {'rounds': 12},
    );
    expect(hash.info('plain:password').driver, isNull);
    expect(hash.isHashed('nope'), isFalse);
  });

  test('verifies a hash produced by Laravel (bcrypt \$2y\$)', () async {
    const laravel =
        r'$2y$10$92IXUNpkjO0rOQ5byMi.Ye4oKoEa3Ro9llC/.og/at2.uheWG/igi';
    final hash = HashManager(config(HashDriver.bcrypt));
    expect(await hash.check('password', laravel), isTrue);
    expect(await hash.check('Password', laravel), isFalse);
    // Cost 10 differs from configured 4 → upgrade on next login.
    expect(hash.needsRehash(laravel), isTrue);
  });

  test('needsRehash flags a driver change', () async {
    final bcrypt = HashManager(config(HashDriver.bcrypt));
    final argon = HashManager(config(HashDriver.argon2id, verify: false));
    final hashed = await bcrypt.make('pw');
    expect(argon.needsRehash(hashed), isTrue);
    expect(await argon.check('pw', hashed), isTrue);
  });

  test('each cost of Argon2id that differs asks for a new hash', () {
    const hashed = r'$argon2id$v=19$m=64,t=2,p=1$c2FsdHNhbHQ$aGFzaGhhc2g';
    bool needs({int memory = 64, int time = 2, int threads = 1}) => HashManager(
      HashConfig(
        driver: .argon2id,
        argonMemory: memory,
        argonTime: time,
        argonThreads: threads,
      ),
    ).needsRehash(hashed);
    expect(needs(), isFalse);
    expect(needs(memory: 128), isTrue);
    expect(needs(time: 3), isTrue);
    expect(needs(threads: 2), isTrue);
  });

  test(
    'verify=true accepts the strong family across a driver switch (ADR-024)',
    () async {
      final bcrypt = HashManager(config(HashDriver.bcrypt));
      final argon = HashManager(config(HashDriver.argon2id));
      final fromBcrypt = await bcrypt.make('pw');
      expect(await argon.check('pw', fromBcrypt), isTrue);
      expect(argon.needsRehash(fromBcrypt), isTrue);
      expect(await bcrypt.check('pw', await argon.make('pw')), isTrue);
    },
  );

  test(
    'verify=true refuses weak foreign algorithms (downgrade protection)',
    () async {
      final pbkdf2 = HashManager(config(HashDriver.pbkdf2));
      final bcrypt = HashManager(config(HashDriver.bcrypt));
      final hashed = await pbkdf2.make('pw');
      expect(() => bcrypt.check('pw', hashed), throwsA(isA<HashException>()));
    },
  );

  test('bcrypt cost 12 is the default, like Laravel', () {
    const defaults = HashConfig();
    expect(defaults.driver, HashDriver.bcrypt);
    expect(defaults.bcryptRounds, 12);
    expect(HashConfig.fromEnv(Env.fromMap(const {})).driver, HashDriver.bcrypt);
  });

  test('unknown strings never verify', () async {
    final hash = HashManager(config(HashDriver.argon2id));
    expect(await hash.check('pw', 'plain:pw'), isFalse);
    expect(await hash.check('pw', ''), isFalse);
    expect(await hash.check('pw', r'$argon2id$v=19$m=1,t=1,p=1$x$y'), isFalse);
  });

  test('fromEnv lowers cost in testing and validates the driver', () {
    final testing = HashConfig.fromEnv(
      Env.fromMap({'APP_ENV': 'testing', 'HASH_DRIVER': 'bcrypt'}),
    );
    expect(testing.driver, HashDriver.bcrypt);
    expect(testing.bcryptRounds, 4);
    final production = HashConfig.fromEnv(
      Env.fromMap({'APP_ENV': 'production'}),
    );
    expect(production.argonMemory, 65536);
    expect(
      () => HashConfig.fromEnv(Env.fromMap({'HASH_DRIVER': 'md5'})),
      throwsA(isA<ConfigException>()),
    );
  });

  test('crc32b is the CRC-32 of PHP', () {
    // The check value of CRC-32/ISO-HDLC.
    expect(crc32b('123456789'.codeUnits), 'cbf43926');
    expect(crc32b(const []), '00000000');
  });

  test('constant time comparison and random strings', () {
    expect(constantTimeEquals('abc', 'abc'), isTrue);
    expect(constantTimeEquals('abc', 'abd'), isFalse);
    expect(constantTimeEquals('abc', 'abcd'), isFalse);
    expect(constantTimeEquals('abcd', 'abc'), isFalse);
    expect(constantTimeEquals('', ''), isTrue);
    expect(constantTimeEquals('', 'a'), isFalse);
    expect(constantTimeEquals('é€😀', 'é€😀'), isTrue);
    expect(constantTimeEquals('é', 'e'), isFalse);
    // Two whose low bytes are the same.
    expect(constantTimeEquals('\u0161', 'a'), isFalse);
    // In UTF-8 half a pair and the replacement character are the same.
    expect(constantTimeEquals('\ud800', '\ufffd'), isFalse);
    // One place at a time, whichever it is.
    final hash = '0123456789abcdef' * 4;
    for (var i = 0; i < hash.length; i++) {
      final other = hash.replaceRange(i, i + 1, 'x');
      expect(constantTimeEquals(hash, other), isFalse, reason: '$i');
    }
    final token = secureRandomString(40);
    expect(token, hasLength(40));
    expect(token, matches(RegExp(r'^[A-Za-z0-9]+$')));
    expect(secureRandomString(40), isNot(token));
  });
}
