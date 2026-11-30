import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class Account extends Model with AuthenticatableModel {
  static final ModelDefinition<Account> definition = ModelDefinition<Account>(
    table: 'accounts',
    factory: Account.new,
    fillable: ['email', 'password'],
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
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('accounts');
}

/// A credential that is left out of the map altogether.
const Object absent = #absent;

const String right = 'secret';

/// The ways a login fails: who it names and what it sends as the password.
const List<({String name, String? email, Object? password})> failures = [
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
  (name: 'an empty password', email: 'ana@x.io', password: ''),
];

/// The session guards of the application, and the credential key of each.
const Map<String, String> guards = {'web': 'password', 'kiosk': 'pin'};

void main() {
  late Directory base;
  late Application app;
  late TestClient client;
  late HashManager hash;
  final checked = <String>[];
  final made = <String>[];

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
          for (final MapEntry(key: guard, value: key) in guards.entries) {
            auth.session<Account>(
              guard,
              ModelUserProvider<Account>(Account.definition, passwordKey: key),
            );
          }
        })
        .withRouting(
          web: (router) => router.group((r) {
            // The credentials of a row of [failures], or the right ones
            // for `-1`, on the guard and through the method the path names.
            r.post('/{guard}/{method}/{row}', (request) async {
              final name = request.routeParams['guard']!;
              final guard =
                  App.make<AuthManager>().guard(name) as SessionGuard<Account>;
              final row = int.parse(request.routeParams['row']!);
              final (email, password) = row < 0
                  ? ('ana@x.io', right as Object?)
                  : (failures[row].email, failures[row].password);
              final credentials = <String, Object?>{
                'email': ?email,
                if (!identical(password, absent)) guards[name]!: password,
              };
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
        });
      }
    });
    client = TestClient(app);
    hash
      ..onCheck = checked.add
      ..onMake = made.add;
  });

  tearDownAll(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  /// The answer of a login and the checks it cost, each of the configured
  /// driver and cost; it makes no hash.
  Future<(Map<String, Object?>, int)> login(
    String guard,
    String method,
    int row,
  ) async {
    checked.clear();
    made.clear();
    final response = await client.post(
      '/$guard/$method/$row',
      headers: const {'accept': 'application/json'},
    );
    expect(response.status, 200, reason: '$guard $method $row');
    expect(made, isEmpty, reason: '$guard $method $row');
    for (final hashed in checked) {
      expect(hash.info(hashed).driver, hash.config.driver, reason: hashed);
      expect(hash.needsRehash(hashed), isFalse, reason: hashed);
    }
    return (response.jsonMap, checked.length);
  }

  for (final guard in guards.keys) {
    for (final method in ['attempt', 'validate']) {
      test('a failed $method on the $guard guard costs one password check, '
          'whatever the reason', () async {
        final answers = <String>{};
        for (var row = 0; row < failures.length; row++) {
          final (answer, checks) = await login(guard, method, row);
          expect(checks, 1, reason: failures[row].name);
          answers.add('$answer');
        }
        // Every failure answers alike, logs nobody in, and none throws.
        expect(answers, {'{ok: false, user: null}'});
      });

      test(
        'a $method on the $guard guard that succeeds costs one too',
        () async {
          final (answer, checks) = await login(guard, method, -1);
          expect(checks, 1);
          expect(answer['ok'], isTrue);
          expect(answer['user'], method == 'attempt' ? isNotNull : isNull);
        },
      );
    }
  }
}
