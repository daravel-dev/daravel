import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class Account extends Model with AuthenticatableModel {
  static final ModelDefinition<Account> definition = ModelDefinition<Account>(
    table: 'accounts',
    factory: Account.new,
    fillable: ['email', 'password', 'code'],
    hidden: ['password'],
  );

  @override
  ModelDefinition<Account> get modelDefinition => Account.definition;
}

/// No `pin` column: a lookup that named it would fail.
final class CreateAccounts extends Migration {
  const CreateAccounts();

  @override
  String get name => '2026_01_01_000000_create_accounts';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('accounts', (table) {
    table.id();
    table.string('email').unique();
    table.string('password').nullable();
    table.string('code').nullable();
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('accounts');
}

/// A provider that hashes nothing: it finds an account by its e-mail and
/// checks a one-time code.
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
  ) async => credentials['code'] == user.getAttr<String?>('code');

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

/// Stored values that are the hash of no password, by the e-mail of their
/// account. A login checks against the dummy hash for each of them.
final Map<String, String?> unusable = {
  'nohash@x.io': null,
  'empty@x.io': '',
  'plain@x.io': right,
  'lowcost@x.io': '\$2y\$03\$${'a' * 53}',
  'badsalt@x.io': '\$argon2id\$v=19\$m=1024,t=1,p=1\$A\$$digest',
  't0@x.io': '\$argon2id\$v=19\$m=1024,t=0,p=1\$$salt\$$digest',
  'p0@x.io': '\$argon2id\$v=19\$m=1024,t=1,p=0\$$salt\$$digest',
  'm1@x.io': '\$argon2id\$v=19\$m=1,t=1,p=1\$$salt\$$digest',
  'm4g@x.io': '\$argon2id\$v=19\$m=4294967296,t=1,p=1\$$salt\$$digest',
  'm20@x.io':
      '\$argon2id\$v=19\$m=99999999999999999999,t=1,p=1\$$salt\$$digest',
  'i0@x.io': '\$pbkdf2-sha256\$i=0\$$salt\$$digest',
  'i20@x.io': '\$pbkdf2-sha256\$i=99999999999999999999\$$salt\$$digest',
};

/// One way a login fails: who it names, what it sends as the password, and
/// whether the check runs against the stored hash ([real]) or the dummy.
typedef Failure = ({String name, String? email, Object? password, bool real});

final List<Failure> failures = [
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
  for (final email in unusable.keys)
    (name: 'stored: $email', email: email, password: right, real: false),
  (name: 'a wrong password', email: known, password: 'nope', real: true),
  (name: 'a null password', email: known, password: null, real: false),
  (name: 'no password', email: known, password: absent, real: false),
  (name: 'a number as the password', email: known, password: 1234, real: false),
  (name: 'an empty password', email: known, password: '', real: true),
];

/// The session guards with a [ModelUserProvider]: the credential each
/// provider reads the password from, and whether the provider has a hasher
/// of its own.
const Map<String, ({String key, bool own})> guards = {
  'web': (key: 'password', own: false),
  'kiosk': (key: 'pin', own: false),
  'own': (key: 'pin', own: true),
};

/// What is sent to the `otp` guard, whose provider is a [CodeProvider].
const Map<String, Map<String, Object?>> codes = {
  'no-such-user': {'email': 'ghost@x.io', 'code': code},
  'another-code': {'email': 'ana@x.io', 'code': '000000'},
  'the-code': {'email': 'ana@x.io', 'code': code},
  'no-such-user-and-a-password': {'email': 'ghost@x.io', 'password': 'guess'},
};

void main() {
  late Directory base;
  late Application app;
  late TestClient client;

  /// The hasher of the container, and the one a provider was given.
  late HashManager hash;
  final own = HashManager(const HashConfig(bcryptRounds: 5, concurrency: 1));

  setUpAll(() async {
    base = Directory.systemTemp.createTempSync('daravel_login_checks');
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withLogLevel(LogLevel.critical)
        .withSession(csrfExcept: const ['*'])
        .withMigrations(const [CreateAccounts()])
        .withAuth((auth) {
          for (final MapEntry(key: guard, value: (:key, own: usesOwn))
              in guards.entries) {
            auth.session<Account>(
              guard,
              ModelUserProvider<Account>(
                Account.definition,
                passwordKey: key,
                hasher: usesOwn ? own : null,
              ),
            );
          }
          auth.session<Account>('otp', const CodeProvider());
        })
        .withRouting(
          web: (router) => router.group((r) {
            // The credentials of a row of [failures] (the right ones for
            // `-1`) or of an entry of [codes], on the guard and through
            // the method the path names.
            r.post('/{guard}/{method}/{sent}', (request) async {
              final name = request.routeParams['guard']!;
              final guard =
                  App.make<AuthManager>().guard(name) as SessionGuard<Account>;
              final sent = request.routeParams['sent']!;
              final Map<String, Object?> credentials;
              if (name == 'otp') {
                credentials = codes[sent]!;
              } else {
                final row = int.parse(sent);
                var (email, password) = row < 0
                    ? (known as String?, right as Object?)
                    : (failures[row].email, failures[row].password);
                if (email == known) {
                  email = guards[name]!.own ? 'bo@x.io' : 'ana@x.io';
                }
                credentials = {
                  'email': ?email,
                  if (!identical(password, absent)) guards[name]!.key: password,
                };
              }
              return {
                'ok': request.routeParams['method'] == 'attempt'
                    ? await guard.attempt(credentials)
                    : await guard.validate(credentials),
                'user': await guard.id(),
              };
            });
          }, middleware: const ['web']),
        )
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
        ...unusable,
      };
      for (final MapEntry(key: email, value: password) in accounts.entries) {
        await Account.definition.query().create({
          'email': email,
          'password': password,
          'code': code,
        });
      }
    });
    client = TestClient(app);
  });

  tearDownAll(() async {
    await own.close();
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  /// The answer of a login and what it cost [worker]: how many checks ran,
  /// and the last of them. No hash is made, and the other hasher does
  /// nothing.
  Future<
    (
      Map<String, Object?>,
      int,
      ({
        HashDriver driver,
        Map<String, int> options,
        bool dummy,
        int plainLength,
      })?,
    )
  >
  login(HashManager worker, String guard, String method, Object sent) async {
    final idle = identical(worker, hash) ? own : hash;
    final before = (worker.checks, worker.makes, idle.checks, idle.makes);
    final response = await client.post(
      '/$guard/$method/$sent',
      headers: const {'accept': 'application/json'},
    );
    final reason = '$guard $method $sent';
    expect(response.status, 200, reason: reason);
    expect(worker.makes, before.$2, reason: reason);
    expect((idle.checks, idle.makes), (before.$3, before.$4), reason: reason);
    final checks = worker.checks - before.$1;
    return (response.jsonMap, checks, checks == 0 ? null : worker.lastCheck);
  }

  for (final MapEntry(key: guard, value: (key: _, own: usesOwn))
      in guards.entries) {
    for (final method in ['attempt', 'validate']) {
      test('a failed $method on the $guard guard costs one password check, '
          'whatever the reason', () async {
        final worker = usesOwn ? own : hash;
        final answers = <String>{};
        for (final (row, failure) in failures.indexed) {
          final (answer, checks, last) = await login(
            worker,
            guard,
            method,
            row,
          );
          final password = failure.password;
          expect(checks, 1, reason: failure.name);
          expect(last!.dummy, !failure.real, reason: failure.name);
          expect(
            last.plainLength,
            password is String ? password.length : 0,
            reason: failure.name,
          );
          if (last.dummy) {
            // The dummy hash is one of the hasher's own configuration.
            expect(last.driver, HashDriver.bcrypt, reason: failure.name);
            expect(last.options, {
              'rounds': worker.config.bcryptRounds,
            }, reason: failure.name);
          }
          answers.add('$answer');
        }
        // Every failure answers alike, logs nobody in, and none throws.
        expect(answers, {'{ok: false, user: null}'});
      });

      test(
        'a $method on the $guard guard that succeeds costs one too',
        () async {
          final worker = usesOwn ? own : hash;
          final (answer, checks, last) = await login(worker, guard, method, -1);
          expect((checks, last!.dummy, last.plainLength), (1, false, 6));
          expect(last.options, {'rounds': worker.config.bcryptRounds});
          expect(answer['ok'], isTrue);
          expect(answer['user'], method == 'attempt' ? isNotNull : isNull);
        },
      );
    }
  }

  for (final method in ['attempt', 'validate']) {
    test('a provider that checks no password costs no password check: '
        '$method', () async {
      for (final sent in ['no-such-user', 'another-code']) {
        final (answer, checks, _) = await login(hash, 'otp', method, sent);
        expect(checks, 0, reason: sent);
        expect('$answer', '{ok: false, user: null}', reason: sent);
      }
      final (answer, checks, _) = await login(hash, 'otp', method, 'the-code');
      expect((checks, answer['ok']), (0, true));
    });

    test('and one check when it is sent a password and no user matches: '
        '$method', () async {
      final (answer, checks, last) = await login(
        hash,
        'otp',
        method,
        'no-such-user-and-a-password',
      );
      expect('$answer', '{ok: false, user: null}');
      expect((checks, last!.dummy, last.plainLength), (1, true, 5));
    });
  }
}
