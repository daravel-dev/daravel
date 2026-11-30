@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Account extends Model with AuthenticatableModel {
  static final ModelDefinition<Account> definition = ModelDefinition<Account>(
    table: 'accounts',
    factory: Account.new,
    fillable: ['email', 'password', 'password_hint'],
    hidden: ['password'],
  );

  @override
  ModelDefinition<Account> get modelDefinition => Account.definition;

  String get email => getAttr('email');
}

/// No `pin` and no `secret_code` column: a lookup that named one would fail.
final class CreateAccounts extends Migration {
  const CreateAccounts();

  @override
  String get name => '2026_01_01_000000_create_accounts';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('accounts', (table) {
    table.id();
    table.string('email').unique();
    table.string('password').nullable();
    table.string('password_hint').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('accounts');
}

/// A provider that hashes nothing: it finds an account by its e-mail and
/// checks a one-time code (kept in `password_hint` here).
final class CodeProvider implements UserProvider<Account> {
  const CodeProvider();

  @override
  String get morphClass => 'account';

  @override
  Future<Account?> retrieveById(Object id) =>
      Account.definition.query().find(id);

  @override
  Future<Account?> retrieveByCredentials(Map<String, Object?> credentials) =>
      Account.definition.query().where('email', credentials['email']).first();

  @override
  Future<bool> validateCredentials(
    Account user,
    Map<String, Object?> credentials,
  ) async => credentials['code'] == user.getAttr<String?>('password_hint');

  @override
  Future<Account?> retrieveByToken(Object id, String token) async => null;

  @override
  Future<void> updateRememberToken(Account user, String token) async {}

  @override
  Future<void> rehashPasswordIfRequired(
    Account user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) async {}
}

/// A credential that is left out of the map altogether.
const Object absent = #absent;

const String right = 'secret';

/// The account of a guard whose stored hash its hasher made of [right].
const String known = 'known';

/// The one-time code of every account, for [CodeProvider].
const String code = '246810';

/// Sixteen bytes and thirty-two, in base64 without padding: what stands
/// where a hash has its salt and its digest.
const String salt = 'c2FsdHNhbHRzYWx0c2FsdA';
const String digest = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

/// A stored value that is the hash of no password used here. [runs] is the
/// driver whose check runs against the value itself, where `HASH_VERIFY`
/// lets it; null when no check runs against it. [weight] is 0 for a check
/// that takes milliseconds, 1 for one that is run once, 2 for one that is
/// never run here.
typedef Stored = ({String name, String? value, HashDriver? runs, int weight});

Stored stored(String name, String? value, {HashDriver? runs, int weight = 0}) =>
    (name: name, value: value, runs: runs, weight: weight);

String argon2id(
  String parameters, {
  String salt = salt,
  String digest = digest,
}) => '\$argon2id\$v=19\$$parameters\$$salt\$$digest';

String pbkdf2(
  String iterations, {
  String salt = salt,
  String digest = digest,
}) => '\$pbkdf2-sha256\$i=$iterations\$$salt\$$digest';

final List<Stored> storedValues = [
  stored('no stored hash', null),
  stored('an empty string', ''),
  stored('whitespace', ' '),
  stored('text no driver reads', right),
  stored('bcrypt, one character short', '\$2y\$04\$${'a' * 52}'),
  stored('bcrypt, one character more', '\$2y\$04\$${'a' * 54}'),
  stored('bcrypt, cost 03', '\$2y\$03\$${'a' * 53}'),
  stored('bcrypt, cost 32', '\$2y\$32\$${'a' * 53}'),
  stored('bcrypt, characters outside its alphabet', '\$2y\$04\$${'!' * 53}'),
  stored(r'a $2x$ prefix', '\$2x\$04\$${'a' * 53}'),
  stored(
    'argon2id, a salt that is not base64',
    argon2id('m=1024,t=1,p=1', salt: 'A'),
  ),
  stored(
    'argon2id, another digest',
    argon2id('m=16384,t=2,p=1', digest: 'AAAA'),
    runs: HashDriver.argon2id,
    weight: 1,
  ),
  stored('argon2id without t and p', argon2id('m=1024')),
  stored('argon2id, t=0', argon2id('m=1024,t=0,p=1')),
  stored('argon2id, p=0', argon2id('m=1024,t=1,p=0')),
  stored('argon2id, m=1', argon2id('m=1,t=1,p=1')),
  stored('argon2id, m=7 for p=1', argon2id('m=7,t=1,p=1')),
  stored('argon2id, m=31 for p=4', argon2id('m=31,t=1,p=4')),
  stored(
    'argon2id, m=8 and t=1',
    argon2id('m=8,t=1,p=1'),
    runs: HashDriver.argon2id,
  ),
  stored('argon2id, m=4294967296', argon2id('m=4294967296,t=1,p=1')),
  stored('argon2id, m=1048576', argon2id('m=1048576,t=1,p=1')),
  stored(
    'argon2id, one KiB above the most memory',
    argon2id('m=${HashManager.maxArgonMemory + 1},t=1,p=1'),
  ),
  stored(
    'argon2id, m=131072 and t=2',
    argon2id('m=131072,t=2,p=1'),
    runs: HashDriver.argon2id,
    weight: 1,
  ),
  stored(
    'argon2id, m of twenty digits',
    argon2id('m=99999999999999999999,t=1,p=1'),
  ),
  stored(
    'argon2id, t of twenty digits',
    argon2id('m=1024,t=99999999999999999999,p=1'),
  ),
  stored(
    'argon2id, p of nineteen digits',
    argon2id('m=1024,t=1,p=4611686018427387904'),
  ),
  stored(
    'argon2id, p=64 with m=16384 and t=2',
    argon2id('m=16384,t=2,p=64'),
    runs: HashDriver.argon2id,
    weight: 1,
  ),
  stored('pbkdf2, i=0', pbkdf2('0')),
  stored('pbkdf2, i=1', pbkdf2('1'), runs: HashDriver.pbkdf2),
  stored('pbkdf2, a salt that is not base64', pbkdf2('1000', salt: 'A')),
  stored(
    'pbkdf2, another digest',
    pbkdf2('1000', digest: 'AAAA'),
    runs: HashDriver.pbkdf2,
  ),
  stored('pbkdf2, i of twenty digits', pbkdf2('99999999999999999999')),
  stored(
    'pbkdf2, i=2000000',
    pbkdf2('2000000'),
    runs: HashDriver.pbkdf2,
    weight: 2,
  ),
];

/// Whether a login checks its password against [value] itself under
/// [config]; otherwise it checks against the dummy hash.
bool checksStored(Stored value, HashConfig config) {
  final runs = value.runs;
  return runs != null &&
      !(config.verify &&
          runs != config.driver &&
          !strongDrivers.contains(runs));
}

/// The parameters of a hash made with [config].
Map<String, int> configured(HashConfig config) => switch (config.driver) {
  HashDriver.bcrypt => {'rounds': config.bcryptRounds},
  HashDriver.argon2id => {
    'memory': config.argonMemory,
    'time': config.argonTime,
    'threads': config.argonThreads,
  },
  HashDriver.pbkdf2 => {'iterations': config.pbkdf2Iterations},
};

/// One way a login fails: who it names, what it sends as the password, and
/// whether the check runs against the stored hash ([real]) or the dummy.
typedef Failure = ({String name, String? email, Object? password, bool real});

const List<Failure> byCredentials = [
  (name: 'no such user', email: 'ghost@x.io', password: right, real: false),
  (
    name: 'no such user, null',
    email: 'ghost@x.io',
    password: null,
    real: false,
  ),
  (
    name: 'no such user, none',
    email: 'ghost@x.io',
    password: absent,
    real: false,
  ),
  (
    name: 'no such user, a number',
    email: 'ghost@x.io',
    password: 1234,
    real: false,
  ),
  (name: 'no such user, empty', email: 'ghost@x.io', password: '', real: false),
  (
    name: 'a password and nothing else',
    email: null,
    password: right,
    real: false,
  ),
  (name: 'nothing at all', email: null, password: absent, real: false),
  // The right password of an account whose hash `HASH_VERIFY` refuses.
  (name: 'a refused hash', email: 'legacy@x.io', password: right, real: false),
  (name: 'a wrong password', email: known, password: 'nope', real: true),
  (name: 'a null password', email: known, password: null, real: false),
  (name: 'no password', email: known, password: absent, real: false),
  (name: 'a number as the password', email: known, password: 1234, real: false),
  (
    name: 'a list as the password',
    email: known,
    password: [right],
    real: false,
  ),
  (name: 'an empty password', email: known, password: '', real: true),
];

/// The guards of the application: the credential each provider reads the
/// password from, and whether the provider has a hasher of its own.
const Map<String, ({String key, bool own})> guards = {
  'token': (key: 'password', own: false),
  'jwt': (key: 'password', own: false),
  'pin': (key: 'pin', own: false),
  'code': (key: 'secret_code', own: false),
  'own': (key: 'password', own: true),
  'own-jwt': (key: 'pin', own: true),
};

Map<String, Object?> credentials(String key, String? email, Object? password) =>
    {'email': ?email, if (!identical(password, absent)) key: password};

typedef Check = ({
  HashDriver driver,
  Map<String, int> options,
  bool dummy,
  int plainLength,
});

void main() {
  late Application app;

  /// The hasher of the container, and the one two providers were given.
  late HashManager hash;
  final own = HashManager(const HashConfig(bcryptRounds: 5, concurrency: 1));

  setUpAll(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': Encrypter.generateKey(),
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateAccounts()])
        .withAuth((auth) {
          ModelUserProvider<Account> provider(String guard) =>
              ModelUserProvider<Account>(
                Account.definition,
                passwordKey: guards[guard]!.key,
                hasher: guards[guard]!.own ? own : null,
              );
          auth
            ..token<Account>('token', provider('token'))
            ..jwt<Account>(
              'jwt',
              provider('jwt'),
              denylist: MemoryJwtDenylist(),
            )
            ..token<Account>('pin', provider('pin'))
            ..token<Account>('code', provider('code'))
            ..token<Account>('own', provider('own'))
            ..jwt<Account>(
              'own-jwt',
              provider('own-jwt'),
              denylist: MemoryJwtDenylist(),
            )
            ..token<Account>('otp', const CodeProvider())
            ..viaRequest<Account>('bare', (_) => null);
        })
        .create();
    await app.boot();
    hash = await app.run(() => Hash.manager);
    hash.recordChecks = true;
    own.recordChecks = true;
    await app.run(() async {
      await App.make<Migrator>().run();
      final accounts = <String, String?>{
        'ana@x.io': await hash.make(right),
        'bo@x.io': await own.make(right),
        'legacy@x.io': await hash.make(right, driver: HashDriver.pbkdf2),
        for (final (i, value) in storedValues.indexed) 's$i@x.io': value.value,
      };
      for (final MapEntry(key: email, value: password) in accounts.entries) {
        await Account.definition.query().create({
          'email': email,
          'password': password,
          'password_hint': code,
        });
      }
    });
  });

  tearDownAll(() async {
    await own.close();
    await app.shutdown();
  });

  /// What [body] cost [worker]: its result, how many checks ran and the
  /// last of them. No hash is made, and the other hasher does nothing.
  Future<(T, int, Check?)> counting<T>(
    HashManager worker,
    Future<T> Function() body,
  ) async {
    final idle = identical(worker, hash) ? own : hash;
    final before = (worker.checks, worker.makes, idle.checks, idle.makes);
    final result = await app.run(body);
    expect(worker.makes, before.$2, reason: 'no hash is made');
    expect((idle.checks, idle.makes), (before.$3, before.$4));
    final checks = worker.checks - before.$1;
    return (result, checks, checks == 0 ? null : worker.lastCheck);
  }

  /// One check, against the stored hash or the dummy one as [real] says,
  /// of the password [password] (the empty string when it is not one).
  void expectOneCheck(
    HashManager worker,
    int checks,
    Check? last, {
    required bool real,
    required Object? password,
    required String reason,
  }) {
    expect(checks, 1, reason: reason);
    expect(last!.dummy, !real, reason: reason);
    expect(
      last.plainLength,
      password is String ? password.length : 0,
      reason: reason,
    );
    if (last.dummy) {
      // The dummy hash is one of the hasher's own configuration.
      expect(last.driver, worker.config.driver, reason: reason);
      expect(last.options, configured(worker.config), reason: reason);
    }
  }

  /// Each way into a guard that checks credentials: its name, and what it
  /// answers for them (`false` or `null` for a failed login).
  Map<String, Future<Object?> Function(Map<String, Object?>)> entries(
    String guard,
  ) => {
    'validate': (c) => Auth.validate(c, guard: guard),
    'retrieveByCredentials': (c) async =>
        (await Auth.retrieveByCredentials<Account>(c, guard: guard))?.email,
    'once': (c) => Auth.once(c, guard: guard),
  };

  group('a failed login costs one password check, whatever the reason', () {
    for (final MapEntry(key: guard, value: (:key, own: usesOwn))
        in guards.entries) {
      for (final entry in entries(guard).keys) {
        test('$guard guard ($key), $entry', () async {
          final worker = usesOwn ? own : hash;
          final failures = <Failure>[
            for (final failure in byCredentials)
              (
                name: failure.name,
                email: failure.email == known
                    ? (usesOwn ? 'bo@x.io' : 'ana@x.io')
                    : failure.email,
                password: failure.password,
                real: failure.real,
              ),
            for (final (i, value) in storedValues.indexed)
              // A check that takes seconds is run once, further down.
              if (value.weight == 0 || !checksStored(value, worker.config))
                (
                  name: 'stored: ${value.name}',
                  email: 's$i@x.io',
                  password: right,
                  real: checksStored(value, worker.config),
                ),
          ];
          final answers = <Object?>{};
          for (final failure in failures) {
            final (answer, checks, last) = await counting(
              worker,
              () => entries(guard)[entry]!(
                credentials(key, failure.email, failure.password),
              ),
            );
            expectOneCheck(
              worker,
              checks,
              last,
              real: failure.real,
              password: failure.password,
              reason: failure.name,
            );
            answers.add(answer);
          }
          // Every failure answers alike, and none throws.
          expect(answers, {entry == 'retrieveByCredentials' ? null : false});
        });
      }
    }

    test('and so does a login that succeeds', () async {
      for (final MapEntry(key: guard, value: (:key, own: usesOwn))
          in guards.entries) {
        final worker = usesOwn ? own : hash;
        final email = usesOwn ? 'bo@x.io' : 'ana@x.io';
        for (final entry in entries(guard).keys) {
          final (answer, checks, last) = await counting(
            worker,
            () => entries(guard)[entry]!(credentials(key, email, right)),
          );
          expectOneCheck(
            worker,
            checks,
            last,
            real: true,
            password: right,
            reason: '$guard $entry',
          );
          expect(last!.options, configured(worker.config));
          expect(
            answer,
            entry == 'retrieveByCredentials' ? email : true,
            reason: '$guard $entry',
          );
        }
      }
    });

    test('the password is the credential named by passwordKey, also when '
        'a credential named password is sent with it', () async {
      for (final guard in ['pin', 'own-jwt']) {
        final worker = guards[guard]!.own ? own : hash;
        final email = guards[guard]!.own ? 'bo@x.io' : 'ana@x.io';
        Future<(Object?, int, Check?)> login(Map<String, Object?> sent) =>
            counting(worker, () => Auth.validate(sent, guard: guard));

        var (answer, checks, last) = await login({
          'email': email,
          'pin': right,
          'password': 'not-the-pin',
        });
        expect(answer, isTrue, reason: guard);
        expect((checks, last!.plainLength), (1, right.length));

        (answer, checks, last) = await login({
          'email': email,
          'pin': 'not-it',
          'password': right,
        });
        expect(answer, isFalse, reason: guard);
        expect((checks, last!.dummy, last.plainLength), (1, false, 6));

        // No such user: the dummy check is given the pin, too.
        (answer, checks, last) = await login({
          'email': 'ghost@x.io',
          'pin': '1234',
          'password': 'a-longer-password',
        });
        expect(answer, isFalse, reason: guard);
        expect((checks, last!.dummy, last.plainLength), (1, true, 4));
      }
    });
  });

  group('a provider that is not a ModelUserProvider', () {
    Future<(Object?, int, Check?)> login(
      String method,
      Map<String, Object?> sent, {
      String guard = 'otp',
    }) => counting(hash, () => entries(guard)[method]!(sent));

    for (final method in ['validate', 'retrieveByCredentials', 'once']) {
      test('and checks no password costs no password check: $method', () async {
        // No such user.
        var (answer, checks, _) = await login(method, {
          'email': 'ghost@x.io',
          'code': code,
        });
        expect(checks, 0);
        expect(answer, anyOf(false, isNull));
        // A user, and another code.
        (answer, checks, _) = await login(method, {
          'email': 'ana@x.io',
          'code': '000000',
        });
        expect(checks, 0);
        expect(answer, anyOf(false, isNull));
        // A user, and the code.
        (answer, checks, _) = await login(method, {
          'email': 'ana@x.io',
          'code': code,
        });
        expect(checks, 0);
        expect(answer, anyOf(true, 'ana@x.io'));
        // Nothing a password could be read from.
        (answer, checks, _) = await login(method, {
          'email': 'ghost@x.io',
          'password': 1234,
          'api_key': 'k',
        });
        expect(checks, 0);
      });

      test('and is sent a password costs one check when no user matches: '
          '$method', () async {
        final (answer, checks, last) = await login(method, {
          'email': 'ghost@x.io',
          'password': 'guess-it',
        });
        expect(answer, anyOf(false, isNull));
        expectOneCheck(
          hash,
          checks,
          last,
          real: false,
          password: 'guess-it',
          reason: method,
        );
      });
    }

    test('a guard without a provider checks a password it is sent, and '
        'nothing otherwise', () async {
      var (answer, checks, last) = await login('validate', {
        'api_key': 'k',
      }, guard: 'bare');
      expect((answer, checks), (false, 0));
      (answer, checks, last) = await login('validate', const {}, guard: 'bare');
      expect((answer, checks), (false, 0));
      (answer, checks, last) = await login('validate', {
        'password': 'guess-it',
      }, guard: 'bare');
      expect(answer, isFalse);
      expectOneCheck(
        hash,
        checks,
        last,
        real: false,
        password: 'guess-it',
        reason: 'bare',
      );
    });
  });

  group('HashManager.checkLogin', () {
    HashManager manager(HashConfig config) {
      final manager = HashManager(config)..recordChecks = true;
      addTearDown(manager.close);
      return manager;
    }

    test('answers as check does for a password and a hash it reads', () async {
      final hashed = await hash.make(right);
      final before = hash.checks;
      expect(await hash.checkLogin(right, hashed), isTrue);
      expect(await hash.checkLogin('nope', hashed), isFalse);
      expect(await hash.check(right, hashed), isTrue);
      expect(hash.checks, before + 3);
      expect(hash.lastCheck!.dummy, isFalse);
    });

    test('checks against the dummy hash without a password, and answers '
        'false', () async {
      final hashed = await hash.make(right);
      for (final plain in <Object?>[
        null,
        1234,
        [right],
        true,
      ]) {
        final before = (hash.checks, hash.makes);
        expect(await hash.checkLogin(plain, hashed), isFalse);
        expect((hash.checks, hash.makes), (before.$1 + 1, before.$2));
        expect((hash.lastCheck!.dummy, hash.lastCheck!.plainLength), (true, 0));
      }
    });

    const configs = <String, HashConfig>{
      'bcrypt': HashConfig(bcryptRounds: 4, concurrency: 1),
      'bcrypt, HASH_VERIFY off': HashConfig(
        bcryptRounds: 4,
        pbkdf2Iterations: 1000,
        verify: false,
        concurrency: 1,
      ),
      'argon2id': HashConfig(
        driver: HashDriver.argon2id,
        argonMemory: 512,
        argonTime: 2,
        concurrency: 1,
      ),
    };

    for (final MapEntry(key: name, value: config) in configs.entries) {
      test('a stored value that is not the hash of the password costs one '
          'check and answers false, and none throws: $name', () async {
        final hash = manager(config);
        for (final value in storedValues) {
          final real = checksStored(value, config);
          // A check that takes seconds runs once, with the first
          // configuration; one that takes longer, never.
          if (real &&
              (value.weight == 2 || (value.weight == 1 && name != 'bcrypt'))) {
            continue;
          }
          final before = (hash.checks, hash.makes);
          expect(
            await hash.checkLogin(right, value.value),
            isFalse,
            reason: value.name,
          );
          expect(
            (hash.checks, hash.makes),
            (before.$1 + 1, before.$2),
            reason: value.name,
          );
          final last = hash.lastCheck!;
          expect(
            (last.dummy, last.plainLength),
            (!real, 6),
            reason: value.name,
          );
          if (last.dummy) {
            expect(last.driver, config.driver, reason: value.name);
            expect(last.options, configured(config), reason: value.name);
          }
        }
      });

      test('info, isHashed, needsRehash and isReadable read every stored '
          'value without throwing, and check answers false for one it '
          'does not run: $name', () async {
        final hash = manager(config);
        for (final value in storedValues) {
          final text = value.value;
          if (text == null) {
            continue;
          }
          final parsed = hash.info(text);
          expect(hash.isHashed(text), parsed.driver != null);
          hash.needsRehash(text);
          // Readable or not is read from the text, whatever HASH_VERIFY.
          expect(hash.isReadable(text), value.runs != null, reason: value.name);
          final refused =
              parsed.driver != null &&
              config.verify &&
              parsed.driver != config.driver &&
              !strongDrivers.contains(parsed.driver);
          if (refused) {
            expect(
              () => hash.check(right, text),
              throwsA(isA<HashException>()),
              reason: value.name,
            );
          } else if (value.runs == null) {
            expect(await hash.check(right, text), isFalse, reason: value.name);
          }
        }
        // Nothing above ran a derivation.
        expect((hash.checks, hash.makes, hash.isolates), (0, 0, 0));
      });
    }

    test('a parameter that does not fit an integer is left out of the '
        'options', () {
      expect(hash.info(argon2id('m=99999999999999999999,t=3,p=1')).options, {
        'time': 3,
        'threads': 1,
      });
      expect(hash.info(pbkdf2('99999999999999999999')).options, isEmpty);
      expect(
        hash.info(pbkdf2('99999999999999999999')).driver,
        HashDriver.pbkdf2,
      );
    });

    test('argon2id is read up to maxArgonMemory KiB, or up to the '
        'configured memory when that is more', () {
      const most = HashManager.maxArgonMemory;
      // 256 MiB.
      expect(most, 262144);
      expect(hash.isReadable(argon2id('m=262144,t=3,p=1')), isTrue);
      expect(hash.isReadable(argon2id('m=262145,t=3,p=1')), isFalse);
      expect(hash.isReadable(argon2id('m=1048576,t=3,p=1')), isFalse);
      expect(hash.isReadable(argon2id('m=$most,t=1,p=1')), isTrue);
      expect(hash.isReadable(argon2id('m=${most + 1},t=1,p=1')), isFalse);
      // As many lanes as the memory holds, and not one more.
      expect(hash.isReadable(argon2id('m=$most,t=1,p=${most ~/ 8}')), isTrue);
      expect(
        hash.isReadable(argon2id('m=$most,t=1,p=${most ~/ 8 + 1}')),
        isFalse,
      );

      final larger = manager(
        const HashConfig(driver: HashDriver.argon2id, argonMemory: most * 2),
      );
      expect(larger.isReadable(argon2id('m=${most * 2},t=1,p=1')), isTrue);
      expect(larger.isReadable(argon2id('m=${most * 2 + 1},t=1,p=1')), isFalse);
      // Reading derives nothing.
      expect((larger.checks, larger.isolates), (0, 0));
    });

    group('a hash HASH_VERIFY refuses', () {
      test('is told to onRefusedHash with the two drivers, checked against '
          'the dummy hash and answered false', () async {
        final hash = manager(const HashConfig(bcryptRounds: 4, concurrency: 1));
        final legacy = await hash.make(right, driver: HashDriver.pbkdf2);
        final told = <(HashDriver, HashDriver)>[];
        hash.onRefusedHash = (stored, configured) =>
            told.add((stored, configured));
        for (final plain in <Object?>[right, 'nope', null]) {
          final before = hash.checks;
          expect(await hash.checkLogin(plain, legacy), isFalse);
          expect((hash.checks, hash.lastCheck!.dummy), (before + 1, true));
        }
        expect(told, List.filled(3, (HashDriver.pbkdf2, HashDriver.bcrypt)));

        // Nothing is told for a hash that is checked, or is not one.
        told.clear();
        await hash.checkLogin('nope', await hash.make(right));
        await hash.checkLogin(right, null);
        await hash.checkLogin(right, 'text');
        await hash.checkLogin(right, argon2id('m=1,t=1,p=1'));
        expect(told, isEmpty);
        expect(() => hash.check(right, legacy), throwsA(isA<HashException>()));
        expect(told, isEmpty, reason: 'check throws instead');
      });

      test('is answered the same when the listener throws', () async {
        final hash = manager(const HashConfig(bcryptRounds: 4, concurrency: 1));
        final legacy = await hash.make(right, driver: HashDriver.pbkdf2);
        var calls = 0;
        hash.onRefusedHash = (_, _) {
          calls++;
          throw StateError('a listener that fails');
        };
        final before = hash.checks;
        expect(await hash.checkLogin(right, legacy), isFalse);
        expect(
          (calls, hash.checks, hash.lastCheck!.dummy),
          (1, before + 1, true),
        );
      });

      test('is checked when HASH_VERIFY is off, and nothing is told', () async {
        final hash = manager(configs['bcrypt, HASH_VERIFY off']!);
        final legacy = await hash.make(right, driver: HashDriver.pbkdf2);
        var calls = 0;
        hash.onRefusedHash = (_, _) => calls++;
        expect(await hash.checkLogin(right, legacy), isTrue);
        expect(await hash.checkLogin('nope', legacy), isFalse);
        expect((calls, hash.lastCheck!.dummy), (0, false));
      });
    });
  });

  group('the dummy hash', () {
    HashManager manager(HashConfig config) {
      final manager = HashManager(config)..recordChecks = true;
      addTearDown(manager.close);
      return manager;
    }

    for (final driver in HashDriver.values) {
      test('of ${driver.name} is one a check derives against', () async {
        final config = HashConfig(
          driver: driver,
          bcryptRounds: 5,
          argonMemory: 512,
          argonTime: 2,
          pbkdf2Iterations: 1200,
          concurrency: 1,
        );
        final hash = manager(config);
        await hash.checkAgainstDummy('guess');
        expect(await hash.checkLogin('guess', null), isFalse);
        expect((hash.checks, hash.makes), (2, 0));
        final last = hash.lastCheck!;
        expect((last.dummy, last.driver, last.plainLength), (true, driver, 5));
        expect(last.options, configured(config));
      });
    }

    test('is not made by a derivation: the first checks of a manager each '
        'ask for one hashing isolate at once', () async {
      final hash = manager(const HashConfig(bcryptRounds: 5, concurrency: 1));
      final first = [
        for (final guess in ['a', 'b', 'c']) hash.checkAgainstDummy(guess),
      ];
      // One runs, and the two others wait for the isolate: nothing else
      // was put ahead of them.
      expect(hash.waiting, 2);
      await Future.wait(first);
      expect((hash.checks, hash.makes), (3, 0));
    });

    const unusable = <String, (HashConfig, String)>{
      'bcrypt rounds 3': (HashConfig(bcryptRounds: 3), 'BCRYPT_ROUNDS'),
      'bcrypt rounds 0': (HashConfig(bcryptRounds: 0), 'BCRYPT_ROUNDS'),
      'bcrypt rounds -1': (HashConfig(bcryptRounds: -1), 'BCRYPT_ROUNDS'),
      'bcrypt rounds 32': (HashConfig(bcryptRounds: 32), 'BCRYPT_ROUNDS'),
      'bcrypt rounds 100': (HashConfig(bcryptRounds: 100), 'BCRYPT_ROUNDS'),
      'argon2id m=31 p=4': (
        HashConfig(
          driver: HashDriver.argon2id,
          argonMemory: 31,
          argonThreads: 4,
        ),
        'ARGON_MEMORY',
      ),
      'argon2id m=4': (
        HashConfig(driver: HashDriver.argon2id, argonMemory: 4),
        'ARGON_MEMORY',
      ),
      'argon2id t=0': (
        HashConfig(
          driver: HashDriver.argon2id,
          argonMemory: 1024,
          argonTime: 0,
        ),
        'ARGON_TIME',
      ),
      'argon2id t=-1': (
        HashConfig(
          driver: HashDriver.argon2id,
          argonMemory: 1024,
          argonTime: -1,
        ),
        'ARGON_TIME',
      ),
      'argon2id p=0': (
        HashConfig(
          driver: HashDriver.argon2id,
          argonMemory: 1024,
          argonThreads: 0,
        ),
        'ARGON_THREADS',
      ),
      'argon2id m=-5': (
        HashConfig(driver: HashDriver.argon2id, argonMemory: -5),
        'ARGON_MEMORY',
      ),
      'pbkdf2 i=0': (
        HashConfig(driver: HashDriver.pbkdf2, pbkdf2Iterations: 0),
        'PBKDF2_ITERATIONS',
      ),
      'pbkdf2 i=-1': (
        HashConfig(driver: HashDriver.pbkdf2, pbkdf2Iterations: -1),
        'PBKDF2_ITERATIONS',
      ),
    };

    for (final MapEntry(key: name, value: (config, setting))
        in unusable.entries) {
      test('of a cost the driver does not run is a ConfigException naming '
          '$setting: $name', () async {
        final hash = manager(config);
        final names = throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains(setting),
          ),
        );
        await expectLater(hash.checkAgainstDummy('guess'), names);
        await expectLater(hash.checkLogin('guess', null), names);
        await expectLater(hash.checkLogin(null, 'text'), names);
        expect((hash.checks, hash.makes, hash.isolates), (0, 0, 0));
      });
    }
  });

  group('a stored argon2id hash above the memory bound', () {
    const bound = HashManager.maxArgonMemory;

    /// A manager, and what its listener was told.
    (HashManager, List<(int, int)>) manager([
      HashConfig config = const HashConfig(bcryptRounds: 4, concurrency: 1),
    ]) {
      final hash = HashManager(config)..recordChecks = true;
      addTearDown(hash.close);
      final told = <(int, int)>[];
      hash.onHashAboveMemoryBound = (stored, bound) =>
          told.add((stored, bound));
      return (hash, told);
    }

    test('is told to onHashAboveMemoryBound with the memory it names and '
        'the bound, checked against the dummy hash and answered '
        'false', () async {
      final (hash, told) = manager();
      final logins = <(Object?, String)>[
        (right, argon2id('m=1048576,t=3,p=1')),
        // Without a password, and with one that is not a string.
        (null, argon2id('m=524288,t=1,p=4')),
        (1234, argon2id('m=${bound + 1},t=1,p=1')),
        (right, argon2id('m=4294967296,t=1,p=1')),
      ];
      for (final (plain, hashed) in logins) {
        final before = hash.checks;
        expect(await hash.checkLogin(plain, hashed), isFalse);
        expect((hash.checks, hash.lastCheck!.dummy), (before + 1, true));
      }
      expect(told, [
        (1048576, bound),
        (524288, bound),
        (bound + 1, bound),
        (4294967296, bound),
      ]);
    });

    test('is told the configured ARGON_MEMORY as the bound when that is '
        'more', () async {
      final (hash, told) = manager(
        const HashConfig(
          bcryptRounds: 4,
          argonMemory: bound * 2,
          concurrency: 1,
        ),
      );
      expect(
        await hash.checkLogin(right, argon2id('m=${bound * 2 + 1},t=1,p=1')),
        isFalse,
      );
      expect(told, [(bound * 2 + 1, bound * 2)]);
    });

    test('nothing is told for a hash that is read, for one that is not read '
        'for another reason, or through check', () async {
      final (hash, told) = manager();
      final unread = [
        // Above the bound, and not read whatever the bound.
        argon2id('m=1048576,t=0,p=1'),
        argon2id('m=1048576,t=1,p=0'),
        argon2id('m=1048576,t=1,p=1', salt: 'A'),
        argon2id('m=1048576,t=1,p=${1048576 ~/ 8 + 1}'),
        argon2id('m=99999999999999999999,t=1,p=1'),
        // Below the bound.
        argon2id('m=1,t=1,p=1'),
        '\$2y\$03\$${'a' * 53}',
        pbkdf2('0'),
        'text',
        '',
      ];
      for (final hashed in unread) {
        expect(await hash.checkLogin(right, hashed), isFalse, reason: hashed);
      }
      expect(await hash.checkLogin(right, null), isFalse);
      expect(await hash.checkLogin('nope', await hash.make(right)), isFalse);
      expect(await hash.checkLogin(right, argon2id('m=8,t=1,p=1')), isFalse);
      expect(told, isEmpty);

      // check answers false for a hash above the bound, and tells nothing.
      final before = hash.checks;
      expect(await hash.check(right, argon2id('m=1048576,t=3,p=1')), isFalse);
      expect(hash.checks, before);
      expect(told, isEmpty);
    });

    final listeners = <String, void Function(int, int)>{
      'throws': (_, _) => throw StateError('a listener that throws'),
      'fails later, from a future it started': (_, _) async {
        await Future<void>.delayed(Duration.zero);
        throw StateError('a listener that fails later');
      },
      'is an async function that throws': (_, _) async {
        throw StateError('an async listener that throws');
      },
    };

    for (final MapEntry(key: name, value: listener) in listeners.entries) {
      test('is answered the same when the listener $name', () async {
        final (hash, _) = manager();
        var told = 0;
        hash.onHashAboveMemoryBound = (stored, bound) {
          told++;
          return listener(stored, bound);
        };
        final before = hash.checks;
        expect(
          await hash.checkLogin(right, argon2id('m=1048576,t=3,p=1')),
          isFalse,
        );
        expect((told, hash.checks), (1, before + 1));
        expect(hash.lastCheck!.dummy, isTrue);
        // Whatever the listener started has ended by now.
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(await hash.checkLogin(right, null), isFalse);
      });
    }
  });

  group('the configured costs', () {
    test('HashConfig.costProblem refuses what no check runs against, and '
        'nothing else', () {
      final hash = HashManager(const HashConfig());
      addTearDown(hash.close);
      for (var rounds = -1; rounds <= 40; rounds++) {
        final config = HashConfig(bcryptRounds: rounds);
        final text = '\$2y\$${'$rounds'.padLeft(2, '0')}\$${'a' * 53}';
        expect(
          config.costProblem() == null,
          hash.isReadable(text),
          reason: 'bcrypt rounds $rounds',
        );
        expect(config.costProblem() == null, rounds >= 4 && rounds <= 31);
      }
      for (final memory in [-5, 0, 7, 8, 9, 31, 32, 1024]) {
        for (final time in [-1, 0, 1, 3]) {
          for (final threads in [-1, 0, 1, 4]) {
            final config = HashConfig(
              driver: HashDriver.argon2id,
              argonMemory: memory,
              argonTime: time,
              argonThreads: threads,
            );
            expect(
              config.costProblem() == null,
              hash.isReadable(argon2id('m=$memory,t=$time,p=$threads')),
              reason: 'argon2id m=$memory t=$time p=$threads',
            );
          }
        }
      }
      for (final iterations in [-1, 0, 1, 2, 600000]) {
        final config = HashConfig(
          driver: HashDriver.pbkdf2,
          pbkdf2Iterations: iterations,
        );
        expect(
          config.costProblem() == null,
          hash.isReadable(pbkdf2('$iterations')),
          reason: 'pbkdf2 i=$iterations',
        );
      }
      // Of the driver asked for, or of the configured one.
      const mixed = HashConfig(bcryptRounds: 3, pbkdf2Iterations: 0);
      expect(mixed.costProblem(), contains('BCRYPT_ROUNDS'));
      expect(
        mixed.costProblem(HashDriver.pbkdf2),
        contains('PBKDF2_ITERATIONS'),
      );
      expect(mixed.costProblem(HashDriver.argon2id), isNull);
      // Nothing above ran a derivation.
      expect((hash.checks, hash.makes, hash.isolates), (0, 0, 0));
    });

    const unusable = <String, (HashConfig, HashDriver?, String)>{
      'bcrypt rounds 3': (HashConfig(bcryptRounds: 3), null, 'BCRYPT_ROUNDS'),
      'bcrypt rounds 32': (HashConfig(bcryptRounds: 32), null, 'BCRYPT_ROUNDS'),
      'argon2id asked for, with t=0': (
        HashConfig(argonTime: 0),
        HashDriver.argon2id,
        'ARGON_TIME',
      ),
      'argon2id asked for, with m=31 and p=4': (
        HashConfig(argonMemory: 31, argonThreads: 4),
        HashDriver.argon2id,
        'ARGON_MEMORY',
      ),
      'pbkdf2 asked for, without an iteration': (
        HashConfig(pbkdf2Iterations: 0),
        HashDriver.pbkdf2,
        'PBKDF2_ITERATIONS',
      ),
      'pbkdf2 configured, without an iteration': (
        HashConfig(driver: HashDriver.pbkdf2, pbkdf2Iterations: 0),
        null,
        'PBKDF2_ITERATIONS',
      ),
    };

    for (final MapEntry(key: name, value: (config, driver, setting))
        in unusable.entries) {
      test('make refuses a driver whose cost it does not run, naming '
          '$setting: $name', () async {
        final hash = HashManager(config);
        addTearDown(hash.close);
        await expectLater(
          hash.make(right, driver: driver),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              contains(setting),
            ),
          ),
        );
        // No hash was made, and nothing was handed to a hashing isolate.
        expect((hash.makes, hash.isolates), (0, 0));
      });
    }
  });

  group('in an application', () {
    /// An application with a token guard and a login route for each
    /// account, and the hasher of its container.
    Future<(Application, HashManager)> boot([
      Map<String, String> env = const {},
    ]) async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': Encrypter.generateKey(),
            ...env,
          })
          .withLogLevel(LogLevel.warning)
          .withMigrations(const [CreateAccounts()])
          .withAuth(
            (auth) => auth.token<Account>(
              'token',
              ModelUserProvider<Account>(Account.definition),
            ),
          )
          .withRouting(
            apiPrefix: '',
            api: (router) => router.post(
              '/login/{account}',
              (request) async => {
                'ok': await Auth.validate({
                  'email': '${request.routeParams['account']}@x.io',
                  'password': right,
                }),
              },
            ),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      final hash = await app.run(() => Hash.manager);
      final hashes = {
        'ana': await hash.make(right),
        if (env['PBKDF2_ITERATIONS'] != '0') ...{
          'legacy': await hash.make(right, driver: HashDriver.pbkdf2),
          'older': await hash.make(right, driver: HashDriver.pbkdf2),
          'big': argon2id('m=1048576,t=3,p=1'),
          'bigger': argon2id('m=524288,t=3,p=1'),
        },
      };
      await app.run(() async {
        await App.make<Migrator>().run();
        for (final MapEntry(key: name, value: hashed) in hashes.entries) {
          await Account.definition.query().create({
            'email': '$name@x.io',
            'password': hashed,
          });
        }
      });
      return (app, hash);
    }

    Future<String> post(Application app, String account) async {
      final response = await app.handle(
        Request.fake(method: 'POST', path: '/login/$account'),
      );
      return '${response.status} ${await response.bodyText()}';
    }

    test('the hasher keeps nothing about the passwords it checks unless a '
        'test asks for it', () async {
      final (app, hash) = await boot();
      expect(hash.recordChecks, isFalse);
      final before = hash.checks;
      expect(await post(app, 'ana'), '200 {"ok":true}');
      expect(await post(app, 'ghost'), '200 {"ok":false}');
      expect(await post(app, 'legacy'), '200 {"ok":false}');
      expect(hash.checks, before + 3);
      expect(hash.lastCheck, isNull);

      hash.recordChecks = true;
      expect(await post(app, 'ghost'), '200 {"ok":false}');
      expect(hash.lastCheck, isNotNull);
      hash.recordChecks = false;
      expect(hash.lastCheck, isNull);
      expect(await post(app, 'ana'), '200 {"ok":true}');
      expect(hash.lastCheck, isNull);
    });

    test('a login that meets a hash HASH_VERIFY refuses is logged as one '
        'warning for many of them, naming the drivers and HASH_VERIFY and '
        'nothing of the account', () async {
      final (app, hash) = await boot();
      hash.recordChecks = true;
      final legacy = await app.run(
        () async =>
            (await Account.definition
                    .query()
                    .where('email', 'legacy@x.io')
                    .first())!
                .authPassword!,
      );
      final logs = await app.run(() async => Log.spy());

      for (var i = 0; i < 6; i++) {
        final before = (hash.checks, hash.makes);
        final answer = await app.run(
          () => Auth.validate({
            'email': i.isEven ? 'legacy@x.io' : 'older@x.io',
            'password': right,
          }),
        );
        expect(answer, isFalse);
        expect((hash.checks, hash.makes), (before.$1 + 1, before.$2));
        expect(hash.lastCheck!.dummy, isTrue);
      }

      final warnings = logs.matching(LogLevel.warning);
      expect(warnings, hasLength(1));
      final line = '${warnings.single.message} ${warnings.single.context}';
      expect(line, contains('HASH_VERIFY'));
      expect(line, contains('pbkdf2'));
      expect(line, contains('HASH_DRIVER is bcrypt'));
      for (final secret in [legacy, r'$pbkdf2', '@x.io', right, 'legacy']) {
        expect(line, isNot(contains(secret)));
      }
    });

    test('a login that meets an argon2id hash above the memory bound is '
        'logged as one warning for many of them, with the two numbers and '
        'nothing of the account', () async {
      final (app, hash) = await boot();
      hash.recordChecks = true;
      final logs = await app.run(() async => Log.spy());

      for (var i = 0; i < 6; i++) {
        final before = (hash.checks, hash.makes);
        expect(
          await post(app, i.isEven ? 'big' : 'bigger'),
          '200 {"ok":false}',
        );
        expect((hash.checks, hash.makes), (before.$1 + 1, before.$2));
        expect(hash.lastCheck!.dummy, isTrue);
      }

      final warnings = logs.matching(LogLevel.warning);
      expect(warnings, hasLength(1));
      expect(
        warnings.single.message,
        'A login failed because the stored argon2id hash asks for 1048576 '
        'KiB of memory, above the bound of 262144 KiB. Raise ARGON_MEMORY '
        'to read such hashes.',
      );
      final line = '${warnings.single.message} ${warnings.single.context}';
      for (final secret in [
        salt,
        digest,
        r'$argon2id',
        '@x.io',
        right,
        'big',
      ]) {
        expect(line, isNot(contains(secret)));
      }
    });

    final listeners = <String, void Function(HashDriver, HashDriver)>{
      'throws': (_, _) => throw StateError('a listener that throws'),
      'fails later, from a future it started': (_, _) async {
        await Future<void>.delayed(Duration.zero);
        throw StateError('a listener that fails later');
      },
      'is an async function that throws': (_, _) async {
        throw StateError('an async listener that throws');
      },
    };

    for (final MapEntry(key: name, value: listener) in listeners.entries) {
      test('a login is answered the same when the listener of a refused '
          'hash $name', () async {
        final (app, hash) = await boot();
        hash.recordChecks = true;
        var told = 0;
        hash.onRefusedHash = (stored, configured) {
          told++;
          return listener(stored, configured);
        };

        // Through a guard, and as a request.
        var before = hash.checks;
        final answer = await app.run(
          () => Auth.validate({'email': 'legacy@x.io', 'password': right}),
        );
        expect(answer, isFalse);
        expect(
          (told, hash.checks, hash.lastCheck!.dummy),
          (1, before + 1, true),
        );

        before = hash.checks;
        expect(await post(app, 'legacy'), '200 {"ok":false}');
        expect(
          (told, hash.checks, hash.lastCheck!.dummy),
          (2, before + 1, true),
        );

        // Whatever the listener started has ended by now.
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(await post(app, 'ana'), '200 {"ok":true}');
      });
    }

    const refusedAtBoot = <String, (Map<String, String>, String)>{
      'BCRYPT_ROUNDS=3': ({'BCRYPT_ROUNDS': '3'}, 'BCRYPT_ROUNDS'),
      'BCRYPT_ROUNDS=32': ({'BCRYPT_ROUNDS': '32'}, 'BCRYPT_ROUNDS'),
      'argon2id with ARGON_TIME=0': (
        {'HASH_DRIVER': 'argon2id', 'ARGON_TIME': '0'},
        'ARGON_TIME',
      ),
      'argon2id with ARGON_THREADS=0': (
        {'HASH_DRIVER': 'argon2id', 'ARGON_THREADS': '0'},
        'ARGON_THREADS',
      ),
      'argon2id with ARGON_MEMORY=31 for 4 threads': (
        {'HASH_DRIVER': 'argon2id', 'ARGON_MEMORY': '31', 'ARGON_THREADS': '4'},
        'ARGON_MEMORY',
      ),
      'pbkdf2 with PBKDF2_ITERATIONS=0': (
        {'HASH_DRIVER': 'pbkdf2', 'PBKDF2_ITERATIONS': '0'},
        'PBKDF2_ITERATIONS',
      ),
    };

    for (final MapEntry(key: name, value: (env, setting))
        in refusedAtBoot.entries) {
      test('a cost the configured driver does not run stops the boot, '
          'naming $setting: $name', () async {
        final app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'APP_KEY': Encrypter.generateKey(),
              ...env,
            })
            .withLogLevel(LogLevel.critical)
            .create();
        await expectLater(
          app.boot(),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              contains(setting),
            ),
          ),
        );
      });
    }

    test('the costs of a driver that is not the configured one do not stop '
        'the boot, and Hash.make refuses that driver', () async {
      final (app, hash) = await boot({
        'BCRYPT_ROUNDS': '4',
        'ARGON_TIME': '0',
        'PBKDF2_ITERATIONS': '0',
      });
      await app.run(() async {
        final before = (hash.makes, hash.isolates);
        for (final (driver, setting) in [
          (HashDriver.argon2id, 'ARGON_TIME'),
          (HashDriver.pbkdf2, 'PBKDF2_ITERATIONS'),
        ]) {
          await expectLater(
            Hash.make(right, driver: driver),
            throwsA(
              isA<ConfigException>().having(
                (e) => e.message,
                'message',
                contains(setting),
              ),
            ),
          );
        }
        // Nothing was made, and nothing was handed to a hashing isolate.
        expect((hash.makes, hash.isolates), before);
        expect(await Hash.check(right, await Hash.make(right)), isTrue);
      });
    });
  });

  group('the lookup of ModelUserProvider', () {
    Future<(Account?, List<QueryExecuted>)> lookup(
      String key,
      Map<String, Object?> credentials,
    ) => app.run(() async {
      final provider = ModelUserProvider<Account>(
        Account.definition,
        passwordKey: key,
      );
      final (user, _, queries) = await DB.withQueryCount(
        () => provider.retrieveByCredentials(credentials),
      );
      return (user, queries);
    });

    const secret = 'the-secret-value';
    const byEmail = 'SELECT * FROM "accounts" WHERE "email" = ? LIMIT ?';

    for (final key in ['password', 'pin', 'secret_code']) {
      test('leaves out the credential named by passwordKey: $key', () async {
        final (user, queries) = await lookup(key, {
          'email': 'ana@x.io',
          key: secret,
        });
        expect(user?.email, 'ana@x.io');
        expect(queries.single.sql, byEmail);
        expect(queries.single.bindings, ['ana@x.io', 1]);
      });

      test('asks nothing when $key is the only credential', () async {
        final (user, queries) = await lookup(key, {key: secret});
        expect(user, isNull);
        expect(queries, isEmpty);
      });
    }

    test('leaves out a credential whose name contains password, as '
        'Laravel does, whatever passwordKey is', () async {
      for (final key in ['password', 'pin']) {
        final (user, queries) = await lookup(key, {
          'email': 'ana@x.io',
          'password_hint': 'not the stored hint',
          key: secret,
        });
        expect(user?.email, 'ana@x.io', reason: key);
        expect(queries.single.sql, byEmail, reason: key);
        expect(queries.single.bindings, ['ana@x.io', 1], reason: key);
      }
    });

    test('finds nobody when passwordKey names the column the account is '
        'looked up by', () async {
      final (user, queries) = await lookup('email', {'email': 'ana@x.io'});
      expect(user, isNull);
      expect(queries, isEmpty);
    });

    test('matches a list with whereIn', () async {
      final (user, queries) = await lookup('pin', {
        'email': ['ana@x.io', 'ghost@x.io'],
        'pin': secret,
      });
      expect(user?.email, 'ana@x.io');
      expect(
        queries.single.sql,
        'SELECT * FROM "accounts" WHERE "email" IN (?, ?) LIMIT ?',
      );
      expect(queries.single.bindings, ['ana@x.io', 'ghost@x.io', 1]);
    });

    test('no query of a login names the password credential or holds its '
        'value, on any guard', () async {
      for (final MapEntry(key: guard, value: (:key, own: _))
          in guards.entries) {
        for (final email in ['ana@x.io', 'ghost@x.io']) {
          final (_, _, queries) = await app.run(
            () => DB.withQueryCount(
              () => Auth.validate({'email': email, key: secret}, guard: guard),
            ),
          );
          expect(queries.single.sql, byEmail, reason: '$guard $email');
          expect(queries.single.bindings, [email, 1], reason: '$guard $email');
        }
      }
    });
  });
}
