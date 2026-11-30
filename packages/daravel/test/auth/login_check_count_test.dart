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

/// A credential that is left out of the map altogether.
const Object absent = #absent;

/// One way a login fails: who it names and what it sends as the password.
typedef Failure = ({String name, String? email, Object? password});

const String right = 'secret';

const List<Failure> failures = [
  (name: 'no such user', email: 'ghost@x.io', password: right),
  (name: 'no such user, null password', email: 'ghost@x.io', password: null),
  (name: 'no such user, no password', email: 'ghost@x.io', password: absent),
  (name: 'no such user, a number', email: 'ghost@x.io', password: 1234),
  (name: 'no such user, empty password', email: 'ghost@x.io', password: ''),
  (name: 'a password and nothing else', email: null, password: right),
  (name: 'nothing at all', email: null, password: absent),
  (name: 'no stored hash', email: 'nohash@x.io', password: right),
  (name: 'an empty stored hash', email: 'empty@x.io', password: right),
  (
    name: 'a stored value no driver reads',
    email: 'plain@x.io',
    password: right,
  ),
  (name: 'a hash HASH_VERIFY refuses', email: 'legacy@x.io', password: right),
  (name: 'a bcrypt prefix, unreadable', email: 'lowcost@x.io', password: right),
  (name: 'an argon2id shape, unreadable', email: 'argon@x.io', password: right),
  (name: 'a wrong password', email: 'ana@x.io', password: 'nope'),
  (name: 'a null password', email: 'ana@x.io', password: null),
  (name: 'no password', email: 'ana@x.io', password: absent),
  (name: 'a number as the password', email: 'ana@x.io', password: 1234),
  (name: 'a list as the password', email: 'ana@x.io', password: [right]),
  (name: 'an empty password', email: 'ana@x.io', password: ''),
];

/// The guards of the application, and the credential key of each.
const Map<String, String> guards = {
  'token': 'password',
  'jwt': 'password',
  'pin': 'pin',
  'code': 'secret_code',
};

Map<String, Object?> credentials(String key, String? email, Object? password) =>
    {'email': ?email, if (!identical(password, absent)) key: password};

void main() {
  late Application app;
  late HashManager hash;
  final checked = <String>[];
  final made = <String>[];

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
          ModelUserProvider<Account> provider(String key) =>
              ModelUserProvider<Account>(Account.definition, passwordKey: key);
          auth
            ..token<Account>('token', provider('password'))
            ..jwt<Account>(
              'jwt',
              provider('password'),
              denylist: MemoryJwtDenylist(),
            )
            ..token<Account>('pin', provider('pin'))
            ..token<Account>('code', provider('secret_code'));
        })
        .create();
    await app.boot();
    hash = await app.run(() => Hash.manager);
    await app.run(() async {
      await App.make<Migrator>().run();
      final stored = <String, String?>{
        'ana@x.io': await hash.make(right),
        'nohash@x.io': null,
        'empty@x.io': '',
        'plain@x.io': right,
        'legacy@x.io': await hash.make(right, driver: HashDriver.pbkdf2),
        'lowcost@x.io': '\$2y\$03\$${'a' * 53}',
        'argon@x.io': r'$argon2id$v=19$m=1024,t=1,p=1$A$AAAA',
      };
      for (final MapEntry(key: email, value: password) in stored.entries) {
        await Account.definition.query().create({
          'email': email,
          'password': password,
          'password_hint': 'first pet',
        });
      }
    });
    hash
      ..onCheck = checked.add
      ..onMake = made.add;
  });

  tearDownAll(() => app.shutdown());

  setUp(checked.clear);

  /// The checks [body] cost, each of the configured driver and cost; it
  /// makes no hash.
  Future<(T, int)> counting<T>(Future<T> Function() body) async {
    checked.clear();
    made.clear();
    final result = await app.run(body);
    expect(made, isEmpty);
    for (final hashed in checked) {
      expect(hash.info(hashed).driver, hash.config.driver, reason: hashed);
      expect(hash.needsRehash(hashed), isFalse, reason: hashed);
    }
    return (result, checked.length);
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
    for (final MapEntry(key: guard, value: key) in guards.entries) {
      for (final entry in entries(guard).keys) {
        test('$guard guard ($key), $entry', () async {
          final answers = <Object?>{};
          for (final failure in failures) {
            final (answer, checks) = await counting(
              () => entries(guard)[entry]!(
                credentials(key, failure.email, failure.password),
              ),
            );
            expect(checks, 1, reason: failure.name);
            answers.add(answer);
          }
          // Every failure answers alike, and none throws.
          expect(answers, {entry == 'retrieveByCredentials' ? null : false});
        });
      }
    }

    test('and so does a login that succeeds', () async {
      for (final MapEntry(key: guard, value: key) in guards.entries) {
        for (final entry in entries(guard).keys) {
          final (answer, checks) = await counting(
            () => entries(guard)[entry]!(credentials(key, 'ana@x.io', right)),
          );
          expect(checks, 1, reason: '$guard $entry');
          expect(
            answer,
            entry == 'retrieveByCredentials' ? 'ana@x.io' : true,
            reason: '$guard $entry',
          );
        }
      }
    });
  });

  group('HashManager.checkLogin', () {
    test('answers as check does for a password and a hash it reads', () async {
      final hashed = await hash.make(right);
      checked.clear();
      expect(await hash.checkLogin(right, hashed), isTrue);
      expect(await hash.checkLogin('nope', hashed), isFalse);
      expect(checked, [hashed, hashed]);
    });

    test(
      'checks against the dummy hash otherwise, and answers false',
      () async {
        final legacy = await hash.make(right, driver: HashDriver.pbkdf2);
        final cases = <(Object?, String?)>[
          (right, null),
          (right, ''),
          (right, 'plain'),
          (right, legacy),
          (right, '\$2y\$03\$${'a' * 53}'),
          (right, r'$argon2id$v=19$m=1024,t=1,p=1$A$AAAA'),
          (null, await hash.make(right)),
          (1234, await hash.make(right)),
        ];
        final dummies = <String>{};
        for (final (plain, hashed) in cases) {
          checked.clear();
          made.clear();
          expect(await hash.checkLogin(plain, hashed), isFalse, reason: hashed);
          expect(checked, hasLength(1), reason: hashed);
          expect(made, isEmpty, reason: hashed);
          expect(checked.single, isNot(hashed));
          dummies.add(checked.single);
        }
        // One dummy hash, of the configured driver and cost.
        expect(dummies, hasLength(1));
        expect(hash.info(dummies.single).driver, hash.config.driver);
        expect(hash.needsRehash(dummies.single), isFalse);
      },
    );

    test('Hash.check still throws for a hash HASH_VERIFY refuses', () async {
      final legacy = await hash.make(right, driver: HashDriver.pbkdf2);
      expect(() => hash.check(right, legacy), throwsA(isA<HashException>()));
    });
  });

  group('the dummy hash', () {
    HashManager manager(HashDriver driver) {
      final manager = HashManager(
        HashConfig(
          driver: driver,
          bcryptRounds: 5,
          argonMemory: 512,
          argonTime: 2,
          pbkdf2Iterations: 1200,
          concurrency: 1,
        ),
      );
      addTearDown(manager.close);
      return manager;
    }

    for (final driver in HashDriver.values) {
      test('of ${driver.name} is one a check derives against', () async {
        final hash = manager(driver);
        final seen = <String>[];
        hash.onCheck = seen.add;
        await hash.checkAgainstDummy('guess');
        expect(await hash.checkLogin('guess', null), isFalse);
        // The same hash both times, of this configuration.
        expect(seen, hasLength(2));
        expect(seen.toSet(), hasLength(1));
        expect(hash.info(seen.first).driver, driver);
        expect(hash.needsRehash(seen.first), isFalse);
        // And one a real hash is shaped like.
        final real = await hash.make('guess');
        expect(seen.first, hasLength(real.length));
        expect(await hash.check('guess', seen.first), isFalse);
      });
    }

    test('is not made by a derivation: the first checks of a manager each '
        'ask for one hashing isolate at once', () async {
      final hash = manager(HashDriver.bcrypt);
      final seen = <String>[];
      final made = <String>[];
      hash
        ..onCheck = seen.add
        ..onMake = made.add;
      final first = [
        for (final guess in ['a', 'b', 'c']) hash.checkAgainstDummy(guess),
      ];
      // One runs, and the two others wait for the isolate: nothing else
      // was put ahead of them.
      expect(hash.waiting, 2);
      await Future.wait(first);
      expect(seen, hasLength(3));
      expect(seen.toSet(), hasLength(1));
      expect(made, isEmpty);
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
      for (final MapEntry(key: guard, value: key) in guards.entries) {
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
