@Tags(['security'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

final class Partner extends Model with AuthenticatableModel {
  static final ModelDefinition<Partner> definition = ModelDefinition<Partner>(
    table: 'partners',
    factory: Partner.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<Partner> get modelDefinition => Partner.definition;
}

final class CreatePrincipals extends Migration {
  const CreatePrincipals();

  @override
  String get name => '2026_01_01_000000_create_principals';

  @override
  Future<void> up(SchemaBuilder schema) async {
    for (final table in const ['members', 'partners']) {
      await schema.create(table, (t) {
        t.id();
        t.string('name');
        t.string('password').nullable();
        t.timestamps();
      });
    }
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('members');
    await schema.dropIfExists('partners');
  }
}

/// A second tokens table, whose ids are those of `personal_access_tokens`.
final class CreateVaultTokens extends Migration {
  const CreateVaultTokens();

  @override
  String get name => '2026_01_01_000001_create_vault_tokens';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('vault_tokens', (t) {
    t.id();
    t.string('tokenable_type');
    t.unsignedBigInteger('tokenable_id');
    t.text('name');
    t.string('token', length: 64).unique();
    t.text('abilities').nullable();
    t.timestamp('last_used_at').nullable();
    t.timestamp('expires_at').nullable();
    t.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) =>
      schema.dropIfExists('vault_tokens');
}

/// Hands the application's log to [handler] before the guards register.
final class SpyLog extends ServiceProvider {
  SpyLog(this.handler);

  final MemoryHandler handler;

  @override
  void register(Container container) =>
      container.make<Logger>().addHandler(handler);
}

/// A guard that asks a guard of its own name and decides itself: nobody
/// with the header `x-refuse`, the member whose id is in `x-as`, otherwise
/// the user of the guard it wraps.
final class WrappingGuard extends RequestGuard<Member> {
  WrappingGuard({
    required super.name,
    required this.inner,
    this.setsFirst = false,
  });

  final TokenGuard<Member> inner;

  /// Whether it sets the inner guard's user on itself before it decides.
  final bool setsFirst;

  @override
  Future<Member?> resolveUser(Request request) async {
    final real = await inner.user();
    if (real == null) {
      return null;
    }
    if (setsFirst) {
      setUser(real);
    }
    if (request.header('x-refuse') != null) {
      return null;
    }
    final other = request.header('x-as');
    return other == null
        ? real
        : await inner.provider!.retrieveById(int.parse(other));
  }
}

/// A guard whose name cannot be read (a test double without one).
final class NamelessGuard implements Guard<Member> {
  @override
  String get name => throw UnimplementedError('name');

  @override
  UserProvider<Member>? get provider => null;

  @override
  Future<Member?> user() async => null;

  @override
  Future<Object?> id() async => null;

  @override
  Future<bool> check() async => false;

  @override
  Future<bool> guest() async => true;

  @override
  Future<bool> validate(Map<String, Object?> credentials) async => false;

  @override
  void setUser(Member user) {}

  @override
  void forgetUser() {}
}

/// A guard whose resolve is a closure of the test.
final class ScriptGuard extends RequestGuard<Member> {
  ScriptGuard({required super.name, required this.script});

  final Future<Member?> Function(ScriptGuard guard, Request request) script;

  @override
  Future<Member?> resolveUser(Request request) => script(this, request);
}

/// A guard of an application that keeps a token of its own: the value of
/// the header `x-<name>`, for the member whose id follows the `:`.
final class HeaderGuard extends RequestGuard<Member> {
  HeaderGuard({required super.name});

  @override
  Future<Member?> resolveUser(Request request) async {
    final key = request.header('x-$name');
    if (key == null) {
      return null;
    }
    AuthScope.state().setToken(name, key);
    return Member()..setAttr('id', int.parse(key.split(':').last));
  }

  Future<String?> key() async {
    await user();
    final token = AuthScope.state().tokenOf(name);
    return token is String ? token : null;
  }
}

/// A guard that keeps its token in the value without a guard's name.
final class UnnamedTokenGuard extends RequestGuard<Member> {
  UnnamedTokenGuard({required super.name});

  @override
  Future<Member?> resolveUser(Request request) async {
    final key = request.header('x-$name');
    if (key == null) {
      return null;
    }
    AuthScope.state().token = key;
    return Member()..setAttr('id', 77);
  }

  Future<Object?> key() async {
    await user();
    return AuthScope.state().token;
  }
}

/// A guard that keeps its token in the value without a guard's name, the
/// value of the header `x-<name>`, for the member whose id follows the `:`;
/// its resolve waits for [gate] while it is set.
final class GatedUnnamedGuard extends RequestGuard<Member> {
  GatedUnnamedGuard({required super.name});

  Completer<void>? gate;

  @override
  Future<Member?> resolveUser(Request request) async {
    await gate?.future;
    final key = request.header('x-$name');
    if (key == null) {
      return null;
    }
    AuthScope.state().token = key;
    return Member()..setAttr('id', int.parse(key.split(':').last));
  }
}

/// Members whose lookup by id waits, while [gate] is set, until it
/// completes; [reached] completes when a lookup starts waiting.
final class GatedMembers implements UserProvider<Member> {
  final ModelUserProvider<Member> members = ModelUserProvider<Member>(
    Member.definition,
  );
  Completer<void>? gate;
  Completer<void>? reached;

  @override
  Future<Member?> retrieveById(Object id) async {
    final waiting = gate;
    if (waiting != null) {
      reached?.complete();
      await waiting.future;
    }
    return members.retrieveById(id);
  }

  @override
  Future<Member?> retrieveByCredentials(Map<String, Object?> credentials) =>
      members.retrieveByCredentials(credentials);

  @override
  Future<bool> validateCredentials(
    Member user,
    Map<String, Object?> credentials,
  ) => members.validateCredentials(user, credentials);

  @override
  Future<Member?> retrieveByToken(Object id, String token) =>
      members.retrieveByToken(id, token);

  @override
  Future<void> updateRememberToken(Member user, String token) =>
      members.updateRememberToken(user, token);

  @override
  Future<void> rehashPasswordIfRequired(
    Member user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) => members.rehashPasswordIfRequired(user, credentials, force: force);

  @override
  String get morphClass => members.morphClass;
}

const List<String> tokenGuards = ['api', 'mobile', 'partner', 'vault'];
const List<String> jwtGuards = ['jwt', 'sso'];
const List<String> guards = [...tokenGuards, ...jwtGuards];
const List<String> tokenTables = ['personal_access_tokens', 'vault_tokens'];
const List<String> askedAbilities = ['*', 'read', 'reports', 'vault:open', 'x'];
const String everyGuard = 'api,mobile,partner,vault,jwt,sso';

/// The credentials of the tests, by [Credential.label]: first those no guard
/// accepts, then those that are somebody's.
const List<String> labels = [
  'nothing',
  'garbage',
  // A personal access token whose user was deleted, one that expired, one
  // deleted before the request, and a JWT whose subject was deleted: each
  // looks like a token to a guard, until the guard checks it.
  'pat-orphan',
  'pat-expired',
  'pat-revoked',
  'jwt-orphan',
  'pat-ana',
  'pat-bo',
  'pat-acme',
  'vault-bo',
  'vault-ana',
  'jwt-ana',
  'jwt-bo',
  'sso-acme',
];

/// What a client sends, and what it is to the guards that accept it.
final class Credential {
  const Credential(
    this.label, {
    this.bearer,
    this.guards = const {},
    this.principal,
    this.row,
    this.jti,
    this.abilities = const [],
  });

  /// The name of the personal access token, when it is one.
  final String label;
  final String? bearer;

  /// The guards that authenticate a request with it.
  final Set<String> guards;

  /// `Member#1`.
  final String? principal;

  /// `personal_access_tokens#1`.
  final String? row;
  final String? jti;
  final List<String> abilities;

  /// What tells this credential's token from every other one.
  String get mark => jti ?? label;

  bool can(String ability) =>
      abilities.contains('*') || abilities.contains(ability);

  @override
  String toString() => label;
}

/// What outlives a request: the token rows and the revoked JWT ids.
final class Stored {
  final Set<String> rows = <String>{};
  final Set<String> denied = <String>{};
}

/// The model the guards are held to: within one request every guard has a
/// slot of its own, filled when the guard is first asked, with the
/// credential the request carries at that moment if the guard accepts it.
final class Slots {
  Slots(this.stored);

  final Stored stored;
  final Map<String, Credential?> slot = <String, Credential?>{};
  Credential presented = const Credential('nothing');
  String? active;

  bool _accepts(String guard, Credential credential) =>
      credential.guards.contains(guard) &&
      (credential.row == null || stored.rows.contains(credential.row)) &&
      (credential.jti == null || !stored.denied.contains(credential.jti));

  /// The credential [guard] authenticated with, asking it if need be.
  Credential? resolve(String guard) => slot.putIfAbsent(
    guard,
    () => _accepts(guard, presented) ? presented : null,
  );

  void forget(String guard) => slot.remove(guard);

  /// `revokeCurrent` / `invalidate`: rows deleted, for a token guard.
  int revoke(String guard) {
    final own = resolve(guard);
    if (own == null) {
      return 0;
    }
    forget(guard);
    if (own.jti != null) {
      stored.denied.add(own.jti!);
      return 0;
    }
    return stored.rows.remove(own.row) ? 1 : 0;
  }

  /// The `auth:a,b` middleware.
  bool authenticate(List<String> names) {
    for (final name in names) {
      if (resolve(name) != null) {
        active = name;
        return true;
      }
    }
    return false;
  }

  /// The guard `Auth.tokenGuard()` answers without a name.
  String get unnamedTokenGuard =>
      tokenGuards.contains(active) ? active! : 'api';

  /// The guard `Auth.jwtGuard()` answers without a name.
  String get unnamedJwtGuard => jwtGuards.contains(active) ? active! : 'jwt';

  /// What [report] answers for [guard].
  Map<String, Object?> read(String guard) {
    final own = resolve(guard);
    return {
      'user': own?.principal,
      if (tokenGuards.contains(guard)) ...{
        'token': own?.label,
        for (final ability in askedAbilities)
          'can $ability': own?.can(ability) ?? false,
      },
      if (jwtGuards.contains(guard)) 'jti': own?.jti,
    };
  }

  Map<String, Object?> report() => {
    'active': active ?? 'api',
    for (final guard in guards) guard: read(guard),
  };
}

String? principalOf(Authenticatable? user) =>
    user == null ? null : '${user.runtimeType}#${user.authIdentifier}';

/// What every reader of [name] answers, as JSON.
Future<Map<String, Object?>> readGuard(String name) async {
  final guard = Auth.guard(name);
  return {
    'user': principalOf(await guard.user()),
    if (guard is TokenGuard<Authenticatable>) ...{
      'token': (await guard.currentAccessToken())?.name,
      for (final ability in askedAbilities)
        'can $ability': await guard.tokenCan(ability),
    },
    if (guard is JwtGuard<Authenticatable>) 'jti': (await guard.claims())?.jti,
  };
}

Future<Map<String, Object?>> report() async => {
  'active': Auth.manager.guard().name,
  for (final name in guards) name: await readGuard(name),
};

/// `revokeCurrent` of a token guard, `invalidate` of a JWT guard.
Future<int> revokeOn(String name) async {
  if (tokenGuards.contains(name)) {
    return Auth.tokenGuard(name).revokeCurrent();
  }
  await Auth.jwtGuard(name).invalidate();
  return 0;
}

/// 403 unless the token of [guard] (the guard `Auth.tokenGuard()` answers
/// when null) grants [ability].
Middleware ability(String? guard, String ability) =>
    FunctionalMiddleware((request, next) async {
      if (!await Auth.tokenGuard(guard).tokenCan(ability)) {
        throw const AuthorizationException();
      }
      return next(request);
    });

void main() {
  late Application app;
  late MemoryJwtDenylist denylist;
  late GatedMembers gated;
  late Stored stored;
  late List<Credential> credentials;

  /// The credential called [label], as [seed] last issued it.
  Credential named(String label) =>
      credentials.firstWhere((credential) => credential.label == label);

  /// The credentials that are somebody's.
  List<Credential> real() => [
    for (final credential in credentials)
      if (credential.guards.isNotEmpty) credential,
  ];

  /// The credentials no guard accepts.
  List<Credential> nobodys() => [
    for (final credential in credentials)
      if (credential.guards.isEmpty) credential,
  ];

  /// Empties the token tables and issues every credential anew.
  Future<void> seed() => app.run(() async {
    for (final table in tokenTables) {
      await DB.table(table).truncate();
    }
    final ana = (await Member.definition.query().where('name', 'Ana').first())!;
    final bo = (await Member.definition.query().where('name', 'Bo').first())!;
    final acme = (await Partner.definition.query().first())!;
    stored = Stored();

    Future<Credential> pat(
      Authenticatable user,
      String label,
      String guard,
      Set<String> accepting, [
      List<String> granted = const ['*'],
      DateTime? expiresAt,
    ]) async {
      final issued = await Auth.issueToken(
        user,
        label,
        abilities: granted,
        guard: guard,
        expiresAt: expiresAt,
      );
      final table = Auth.tokenGuard(guard).table;
      final row = '$table#${issued.accessToken.id}';
      stored.rows.add(row);
      return Credential(
        label,
        bearer: issued.plainTextToken,
        guards: accepting,
        principal: accepting.isEmpty ? null : principalOf(user),
        row: row,
        abilities: granted,
      );
    }

    Future<Credential> jwt(
      Authenticatable user,
      String label,
      String guard, {
      bool accepted = true,
    }) async {
      final token = await Auth.issueJwt(user, guard: guard);
      final claims = await Auth.jwtGuard(guard).codec.verify(token);
      return Credential(
        label,
        bearer: token,
        guards: accepted ? {guard} : const {},
        principal: accepted ? principalOf(user) : null,
        jti: claims.jti,
      );
    }

    // A member who has a token and a JWT, and is then deleted.
    final gone = await Member.definition.query().create({'name': 'Gone'});
    final patOrphan = await pat(gone, 'pat-orphan', 'api', const {});
    final jwtOrphan = await jwt(gone, 'jwt-orphan', 'jwt', accepted: false);
    await DB.table('members').where('id', gone.authIdentifier).delete();
    final patExpired = await pat(ana, 'pat-expired', 'api', const {}, const [
      '*',
    ], Clock.now().subtract(const Duration(minutes: 1)));
    // Deleted before any request carries it, once the tokens after it are
    // issued (so that its id is not given again).
    final revoked = await pat(ana, 'pat-revoked', 'api', const {});
    final patRevoked = Credential(
      revoked.label,
      bearer: revoked.bearer,
      abilities: revoked.abilities,
    );

    const members = {'api', 'mobile'};
    credentials = [
      const Credential('nothing'),
      const Credential('garbage', bearer: 'nope'),
      patOrphan,
      patExpired,
      patRevoked,
      jwtOrphan,
      await pat(ana, 'pat-ana', 'api', members),
      await pat(bo, 'pat-bo', 'api', members, ['read']),
      await pat(acme, 'pat-acme', 'partner', {'partner'}, ['reports']),
      await pat(bo, 'vault-bo', 'vault', {'vault'}, ['vault:open']),
      await pat(ana, 'vault-ana', 'vault', {'vault'}),
      await jwt(ana, 'jwt-ana', 'jwt'),
      await jwt(bo, 'jwt-bo', 'jwt'),
      await jwt(acme, 'sso-acme', 'sso'),
    ];
    for (var spare = 0; spare < 4; spare++) {
      await pat(ana, 'vault-spare', 'vault', {'vault'}, ['vault:close']);
    }
    await DB
        .table('personal_access_tokens')
        .where('id', revoked.row!.split('#').last)
        .delete();
    stored.rows.remove(revoked.row);
    expect([for (final credential in credentials) credential.label], labels);
    // Every id a bearer token carries is an id of each tokens table but the
    // one revoked: a guard deleting by another guard's token would delete
    // somebody's row, and one looking up a revoked token finds a row of the
    // other table.
    Set<String> ids(String table) => {
      for (final row in stored.rows)
        if (row.startsWith('$table#')) row.split('#').last,
    };
    final revokedId = revoked.row!.split('#').last;
    expect(ids('vault_tokens'), hasLength(6), reason: '${stored.rows}');
    expect(
      {...ids('personal_access_tokens'), revokedId},
      ids('vault_tokens'),
      reason: '${stored.rows}',
    );
    expect(ids('personal_access_tokens'), isNot(contains(revokedId)));
  });

  setUp(() async {
    denylist = MemoryJwtDenylist();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': Encrypter.generateKey(),
          'AUTH_GUARD': 'api',
        })
        .withMigrations(const [
          CreatePrincipals(),
          CreatePersonalAccessTokensTable(),
          CreateVaultTokens(),
        ])
        .withAuth((auth) {
          final members = ModelUserProvider<Member>(Member.definition);
          final partners = ModelUserProvider<Partner>(Partner.definition);
          auth.token<Member>('api', members);
          auth.token<Member>(
            'mobile',
            members,
            expiration: const Duration(days: 30),
          );
          auth.token<Partner>('partner', partners);
          auth.token<Member>('vault', members, table: 'vault_tokens');
          auth.jwt<Member>('jwt', members, denylist: denylist);
          auth.jwt<Partner>(
            'sso',
            partners,
            denylist: denylist,
            codec: JwtCodec(
              keys: [HmacJwtKey(List<int>.generate(32, (i) => i))],
            ),
          );
          auth.register('key_a', HeaderGuard(name: 'key_a'));
          auth.register('key_b', HeaderGuard(name: 'key_b'));
          auth.register('unnamed', UnnamedTokenGuard(name: 'unnamed'));
          auth.register('gunnamed', GatedUnnamedGuard(name: 'gunnamed'));
          // Guards of a type several models share (an application with
          // several user models): setUser takes any user.
          auth.token<Authenticatable>('poly', members);
          auth.jwt<Authenticatable>('jwtpoly', members, denylist: denylist);
          gated = GatedMembers();
          auth.token<Member>('gated', gated);
        })
        .withRouting(
          apiPrefix: '',
          api: (router) {
            for (final name in guards) {
              router.get('/as/$name', (_) => report()).middleware([
                'auth:$name',
              ]);
            }
            router.get('/any', (_) => report()).middleware([
              'auth:$everyGuard',
            ]);
            router.get('/open', (_) => report());
            router
                .post('/revoke/{guard}', (request) async {
                  final deleted = await revokeOn(
                    request.param<String>('guard'),
                  );
                  return {'deleted': deleted, 'report': await report()};
                })
                .middleware(['auth:$everyGuard']);
            router.get('/reports', (_) => {'ok': true}).middleware([
              'auth:$everyGuard',
              ability(null, 'read'),
            ]);
            router.get('/partner/reports', (_) => {'ok': true}).middleware([
              'auth:$everyGuard',
              ability('partner', 'reports'),
            ]);
          },
        )
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      await Member.definition.query().create({'name': 'Ana'});
      await Member.definition.query().create({'name': 'Bo'});
      await Partner.definition.query().create({'name': 'Acme'});
    });
    await seed();
  });

  tearDown(() => app.shutdown());

  Request requestWith(
    Credential credential, {
    String method = 'GET',
    String path = '/',
    Map<String, String> headers = const {},
  }) => Request.fake(
    method: method,
    path: path,
    headers: {
      if (credential.bearer != null)
        'authorization': 'Bearer ${credential.bearer}',
      ...headers,
    },
  );

  /// Puts a request carrying [credential] into the scope: the guards asked
  /// from now on read it, those asked before keep what they resolved.
  void present(
    Credential credential, {
    Map<String, String> headers = const {},
  }) {
    Container.current.currentScope!.put<Request>(
      requestWith(credential, headers: headers),
    );
  }

  /// Runs [body] as one request carrying [credential].
  Future<T> request<T>(
    Credential credential,
    Future<T> Function() body, {
    Map<String, String> headers = const {},
  }) => app.run(() {
    present(credential, headers: headers);
    return body();
  }, scope: 'request');

  Future<Set<String>> rows() async => {
    for (final table in tokenTables)
      for (final row in await DB.table(table).get()) '$table#${row['id']}',
  };

  /// What marks the token [guard] holds, without asking the guard.
  String? held(String guard) => switch (AuthScope.state().tokenOf(guard)) {
    null => null,
    final PersonalAccessToken token => token.name,
    final JwtClaims claims => claims.jti,
    final other => 'a ${other.runtimeType}',
  };

  /// Asks every reader of [guard]; each answers from the guard's own slot.
  Future<void> expectGuard(Slots model, String guard, String at) async {
    final own = model.resolve(guard);
    final asked = Auth.guard(guard);
    final why = '$at: guard $guard';
    expect(principalOf(await asked.user()), own?.principal, reason: why);
    expect(await asked.check(), own != null, reason: why);
    expect(await asked.guest(), own == null, reason: why);
    expect(await readGuard(guard), model.read(guard), reason: why);
    if (asked is TokenGuard<Authenticatable>) {
      final token = await asked.currentAccessToken();
      expect(
        token == null ? null : '${asked.table}#${token.id}',
        own?.row,
        reason: why,
      );
    }
    expect(held(guard), own?.mark, reason: why);
  }

  /// Compares everything the request and the database hold with [model],
  /// without asking a guard (asking one resolves it).
  Future<void> expectState(Slots model, String at) async {
    final state = AuthScope.state();
    for (final guard in guards) {
      expect(held(guard), model.slot[guard]?.mark, reason: '$at: $guard');
      expect(
        state.resolved.contains(guard),
        model.slot.containsKey(guard),
        reason: '$at: $guard resolved',
      );
    }
    expect(await rows(), model.stored.rows, reason: '$at: rows');
    for (final credential in credentials) {
      final jti = credential.jti;
      if (jti != null) {
        expect(
          await denylist.contains(jti),
          model.stored.denied.contains(jti),
          reason: '$at: $credential revoked',
        );
      }
    }
    expect(Auth.manager.guard().name, model.active ?? 'api', reason: at);
    expect(Auth.tokenGuard().name, model.unnamedTokenGuard, reason: at);
    expect(Auth.jwtGuard().name, model.unnamedJwtGuard, reason: at);
    final holders = model.slot.values.nonNulls.toList();
    final unnamed = model.active != null
        ? model.slot[model.active]
        : holders.length == 1
        ? holders.single
        : null;
    final token = switch (state.token) {
      null => null,
      final PersonalAccessToken token => token.name,
      final JwtClaims claims => claims.jti,
      final other => 'a ${other.runtimeType}',
    };
    expect(token, unnamed?.mark, reason: '$at: AuthState.token');
  }

  /// `revokeCurrent` / `invalidate` on [guard], held to [model].
  Future<void> expectRevoke(Slots model, String guard, String at) async {
    final deleted = await revokeOn(guard);
    expect(deleted, model.revoke(guard), reason: '$at: revoke on $guard');
    await expectState(model, '$at: after revoke on $guard');
  }

  group('what a guard answers on a request another guard authenticated', () {
    test('a token guard, when the JWT guard authenticated', () async {
      await request(named('jwt-ana'), () async {
        expect(await Auth.guard('jwt').check(), isTrue);
        final api = Auth.tokenGuard('api');
        expect(await api.check(), isFalse);
        expect(await api.tokenCan('*'), isFalse);
        expect(await api.tokenCan('read'), isFalse);
        expect(await api.currentAccessToken(), isNull);
        expect(await api.revokeCurrent(), 0);
        expect(
          (await Auth.jwtGuard('jwt').claims())?.jti,
          named('jwt-ana').jti,
        );
      });
    });

    test('the JWT guard, when a token guard authenticated', () async {
      await request(named('pat-ana'), () async {
        expect(await Auth.guard('api').check(), isTrue);
        final jwt = Auth.jwtGuard('jwt');
        expect(await jwt.check(), isFalse);
        expect(await jwt.claims(), isNull);
        await jwt.invalidate();
        expect(await denylist.contains(named('jwt-ana').jti!), isFalse);
        expect(await Auth.tokenGuard('api').tokenCan('*'), isTrue);
      });
    });

    test('a token guard, when another token guard authenticated', () async {
      final before = await app.run(rows);
      await request(named('pat-ana'), () async {
        expect(await Auth.guard('api').check(), isTrue);
        for (final name in ['partner', 'vault']) {
          final other = Auth.tokenGuard(name);
          expect(await other.check(), isFalse, reason: name);
          expect(await other.tokenCan('*'), isFalse, reason: name);
          expect(await other.currentAccessToken(), isNull, reason: name);
          expect(await other.revokeCurrent(), 0, reason: name);
        }
        expect(await rows(), before);
        expect(
          (await Auth.tokenGuard('api').currentAccessToken())?.name,
          'pat-ana',
        );
      });
      expect(await app.run(rows), before);
    });

    test('a JWT guard, when another JWT guard authenticated', () async {
      await request(named('jwt-ana'), () async {
        expect(await Auth.guard('jwt').check(), isTrue);
        final sso = Auth.jwtGuard('sso');
        expect(await sso.check(), isFalse);
        expect(await sso.claims(), isNull);
        await sso.invalidate();
        expect(await denylist.contains(named('jwt-ana').jti!), isFalse);
      });
    });

    test('the guard that authenticated revokes its own token', () async {
      await request(named('pat-acme'), () async {
        expect(await Auth.guard('partner').check(), isTrue);
        expect(await Auth.tokenGuard('api').revokeCurrent(), 0);
        expect(await Auth.tokenGuard('partner').revokeCurrent(), 1);
        expect(await rows(), stored.rows.difference({named('pat-acme').row}));
      });
    });
  });

  group('a token no guard accepts', () {
    for (final label in const [
      'pat-orphan',
      'pat-expired',
      'pat-revoked',
      'jwt-orphan',
    ]) {
      test('$label: a guest on every guard, with no token', () async {
        final credential = named(label);
        final before = await app.run(rows);
        await request(credential, () async {
          final state = AuthScope.state();
          for (final name in guards) {
            expect(await Auth.guard(name).user(), isNull, reason: name);
            expect(state.tokenOf(name), isNull, reason: name);
          }
          for (final name in tokenGuards) {
            final guard = Auth.tokenGuard(name);
            expect(await guard.currentAccessToken(), isNull, reason: name);
            for (final ability in askedAbilities) {
              expect(await guard.tokenCan(ability), isFalse, reason: name);
            }
            expect(await guard.revokeCurrent(), 0, reason: name);
          }
          for (final name in jwtGuards) {
            final guard = Auth.jwtGuard(name);
            expect(await guard.claims(), isNull, reason: name);
            await guard.invalidate();
          }
          expect(state.token, isNull);
        });
        expect(await app.run(rows), before);
        final jti = credential.jti;
        if (jti != null) {
          expect(await denylist.contains(jti), isFalse);
        }
      });
    }

    test('each is refused for the reason its label names', () async {
      // Not as a malformed token: the row or the verified claims are there.
      await app.run(() async {
        Future<Member?> member(Object? id) =>
            Member.definition.query().find(int.parse('$id'));
        final api = Auth.tokenGuard('api');
        final orphan = (await api.findToken(named('pat-orphan').bearer!))!;
        expect(orphan.name, 'pat-orphan');
        expect(orphan.isExpired(Clock.now()), isFalse);
        expect(await member(orphan.tokenableId), isNull);
        final expired = (await api.findToken(named('pat-expired').bearer!))!;
        expect(expired.name, 'pat-expired');
        expect(expired.isExpired(Clock.now()), isTrue);
        expect(await member(expired.tokenableId), isNotNull);
        expect(await api.findToken(named('pat-revoked').bearer!), isNull);
        final claims = await Auth.jwtGuard('jwt').codec
            .verify(named('jwt-orphan').bearer!);
        expect(claims.jti, named('jwt-orphan').jti);
        expect(await member(claims.subject), isNull);
      });
    });
  });

  group('every credential, every guard asked, every reader', () {
    // By label: the credentials are issued in setUp, after the tests are
    // named.
    for (final label in labels) {
      for (final asked in guards) {
        test('$label, $asked asked', () async {
          final credential = named(label);
          final first = credential.guards.isEmpty
              ? null
              : credential.guards.first;

          // Asked before any other guard, and again after them.
          await request(credential, () async {
            final model = Slots(stored)..presented = credential;
            await expectState(model, '$credential: nothing asked');
            await expectGuard(model, asked, '$credential: asked first');
            await expectState(model, '$credential: asked first');
            for (final other in guards) {
              await expectGuard(model, other, '$credential: all asked');
            }
            await expectGuard(model, asked, '$credential: asked again');
            await expectState(model, '$credential: all asked');
          });

          // Asked after the guard that authenticated, which is the
          // request's active guard, as behind `auth:<guard>`.
          await request(credential, () async {
            final model = Slots(stored)..presented = credential;
            if (first != null) {
              await expectGuard(model, first, '$credential: authenticated');
              Auth.manager.useForRequest(first);
              model.active = first;
            }
            await expectGuard(model, asked, '$credential: asked second');
            await expectState(model, '$credential: asked second');
            await expectRevoke(model, asked, '$credential');
            for (final other in guards) {
              await expectGuard(model, other, '$credential: after revoke');
            }
            await expectState(model, '$credential: after revoke');
          });

          // The next request sees what the revocation left.
          await request(credential, () async {
            final model = Slots(stored)..presented = credential;
            for (final other in guards) {
              await expectGuard(model, other, '$credential: next request');
            }
            await expectState(model, '$credential: next request');
          });
        });
      }
    }

    test('eight of the credentials are somebody\'s', () {
      expect(real(), hasLength(8));
      expect({
        for (final credential in real()) ...credential.guards,
      }, unorderedEquals(guards));
    });
  });

  group('two credentials on one request', () {
    test('each guard keeps the token it authenticated with', () async {
      // Somebody's credential beside every other one, in both orders: one
      // that no guard accepts leaves every guard asked for it a guest.
      for (final one in credentials) {
        for (final two in credentials) {
          if (identical(one, two) ||
              (one.guards.isEmpty && two.guards.isEmpty)) {
            continue;
          }
          for (final revoked in [...one.guards, ...two.guards]) {
            await seed();
            // Looked up again: seed() issued them anew.
            final first = named(one.label);
            final second = named(two.label);
            final at = '$first then $second';
            await request(first, () async {
              final model = Slots(stored)..presented = first;
              for (final guard in first.guards) {
                await expectGuard(model, guard, at);
                expect(model.slot[guard], same(first), reason: at);
              }
              present(second);
              model.presented = second;
              for (final guard in second.guards) {
                await expectGuard(model, guard, at);
              }
              for (final guard in guards) {
                await expectGuard(model, guard, at);
              }
              await expectState(model, at);
              await expectRevoke(model, revoked, at);
              for (final guard in guards) {
                await expectGuard(model, guard, '$at: after revoke');
              }
              await expectState(model, '$at: after revoke');
            });
          }
        }
      }
    });

    test('a bearer token and two header keys', () async {
      await request(named('pat-bo'), () async {
        final a = Auth.guard('key_a') as HeaderGuard;
        final b = Auth.guard('key_b') as HeaderGuard;
        expect(await a.key(), 'first:11');
        expect(await b.key(), 'second:12');
        expect(await a.id(), 11);
        expect(await b.id(), 12);
        final api = Auth.tokenGuard('api');
        expect((await api.currentAccessToken())?.name, 'pat-bo');
        expect(await api.tokenCan('read'), isTrue);
        expect(await api.tokenCan('*'), isFalse);
        final state = AuthScope.state();
        expect(state.tokenOf('key_a'), 'first:11');
        expect(state.tokenOf('key_b'), 'second:12');
        expect(state.tokenOf('api'), isA<PersonalAccessToken>());
        expect(state.tokenOf('partner'), isNull);

        a.forgetUser();
        expect(state.tokenOf('key_a'), isNull);
        expect(state.tokenOf('key_b'), 'second:12');
        expect((await api.currentAccessToken())?.name, 'pat-bo');
        expect(await api.revokeCurrent(), 1);
        expect(state.tokenOf('api'), isNull);
        expect(await b.key(), 'second:12');
        expect(await rows(), stored.rows.difference({named('pat-bo').row}));
      }, headers: {'x-key_a': 'first:11', 'x-key_b': 'second:12'});
    });

    test('guards asked at once', () async {
      for (final credential in credentials) {
        await request(credential, () async {
          final model = Slots(stored)..presented = credential;
          await Future.wait([
            for (final guard in guards) Auth.guard(guard).user(),
            for (final guard in tokenGuards)
              Auth.tokenGuard(guard).tokenCan('*'),
            for (final guard in jwtGuards) Auth.jwtGuard(guard).claims(),
          ]);
          for (final guard in guards) {
            model.resolve(guard);
          }
          await expectState(model, '$credential: asked at once');
          for (final guard in guards) {
            await expectGuard(model, guard, '$credential: asked at once');
          }
        });
      }
    });
  });

  group('AuthState', () {
    test('tokenOf and setToken keep one token for each guard name', () {
      final state = AuthState();
      expect(state.tokenOf('api'), isNull);
      state
        ..setToken('api', 'a')
        ..setToken('partner', 'b');
      expect(state.tokenOf('api'), 'a');
      expect(state.tokenOf('partner'), 'b');
      expect(state.tokenOf('token'), isNull);
      state.setToken('api', null);
      expect(state.tokenOf('api'), isNull);
      expect(state.tokenOf('partner'), 'b');
    });

    test('a token of another kind in a guard\'s slot is none for it', () async {
      await request(named('nothing'), () async {
        final claims = await Auth.jwtGuard('jwt').codec
            .verify(named('jwt-ana').bearer!);
        final token = (await Auth.tokenGuard('api')
            .findToken(named('pat-ana').bearer!))!;
        AuthScope.state()
          ..setToken('api', claims)
          ..setToken('jwt', token);
        final api = Auth.tokenGuard('api');
        expect(await api.currentAccessToken(), isNull);
        expect(await api.tokenCan('*'), isFalse);
        expect(await api.revokeCurrent(), 0);
        final jwt = Auth.jwtGuard('jwt');
        expect(await jwt.claims(), isNull);
        await jwt.invalidate();
        expect(await denylist.contains(named('jwt-ana').jti!), isFalse);
        expect(await rows(), stored.rows);
      });
    });

    test('token: the active guard\'s, or the only one held', () async {
      await request(named('pat-ana'), () async {
        final state = AuthScope.state();
        expect(state.token, isNull);
        await Auth.guard('api').user();
        expect(state.token, same(state.tokenOf('api')));
        expect(state.token, isA<PersonalAccessToken>());
        await Auth.guard('partner').user();
        await Auth.guard('jwt').user();
        expect(state.token, same(state.tokenOf('api')));
        await Auth.guard('mobile').user();
        expect(state.tokenOf('mobile'), isNot(same(state.tokenOf('api'))));
        expect(state.token, isNull, reason: 'two guards hold one');
        Auth.manager.useForRequest('mobile');
        expect(state.token, same(state.tokenOf('mobile')));
        Auth.manager.useForRequest('api');
        expect(state.token, same(state.tokenOf('api')));
        Auth.manager.useForRequest('jwt');
        expect(state.token, isNull, reason: 'the active guard holds none');
      });
    });

    test('a value assigned to token is no guard\'s token', () async {
      final everything = (await app.run(
        () => Auth.tokenGuard('api').findToken(named('pat-ana').bearer!),
      ))!;
      expect(everything.can('*'), isTrue);
      final claims = await app.run(
        () => Auth.jwtGuard('jwt').codec.verify(named('jwt-ana').bearer!),
      );
      for (final assigned in <Object>[everything, claims]) {
        await request(named('nothing'), () async {
          final state = AuthScope.state();
          final model = Slots(stored);
          for (final active in [null, ...guards]) {
            if (active != null) {
              Auth.manager.useForRequest(active);
              model.active = active;
            }
            state.token = assigned;
            expect(state.token, same(assigned));
            for (final guard in guards) {
              expect(state.tokenOf(guard), isNull, reason: guard);
              expect(await readGuard(guard), model.read(guard), reason: guard);
              expect(await revokeOn(guard), 0, reason: guard);
            }
            expect(state.token, same(assigned));
            expect(await rows(), stored.rows);
            expect(await denylist.contains(named('jwt-ana').jti!), isFalse);
            // Any guard's forgetUser drops it.
            Auth.guard(active ?? 'partner').forgetUser();
            model.forget(active ?? 'partner');
            expect(state.token, isNull);
          }
        });
      }
    });

    test('null assigned to token forgets every guard\'s token', () async {
      for (final active in [null, 'api', 'mobile', 'jwt']) {
        await seed();
        await request(named('pat-ana'), () async {
          final state = AuthScope.state();
          if (active != null) {
            Auth.manager.useForRequest(active);
          }
          await Auth.guard('api').user();
          await Auth.guard('mobile').user();
          present(named('jwt-ana'));
          await Auth.guard('jwt').user();
          expect(state.tokenOf('api'), isA<PersonalAccessToken>());
          expect(state.tokenOf('jwt'), isA<JwtClaims>());
          state.token = 'something';
          state.token = null;
          final at = 'active guard: $active';
          expect(state.token, isNull, reason: at);
          for (final name in guards) {
            expect(state.tokenOf(name), isNull, reason: '$at: $name');
          }
          // The users stay; no guard answers from a token.
          expect(await Auth.guard('api').check(), isTrue, reason: at);
          expect(await Auth.guard('jwt').check(), isTrue, reason: at);
          for (final name in ['api', 'mobile']) {
            final guard = Auth.tokenGuard(name);
            expect(await guard.tokenCan('*'), isFalse, reason: '$at: $name');
            expect(await guard.currentAccessToken(), isNull, reason: at);
            expect(await guard.revokeCurrent(), 0, reason: '$at: $name');
          }
          expect(await Auth.jwtGuard('jwt').claims(), isNull, reason: at);
          await Auth.jwtGuard('jwt').invalidate();
          expect(await rows(), stored.rows, reason: at);
          expect(await denylist.contains(named('jwt-ana').jti!), isFalse);
          // A guard asked again after its forgetUser() authenticates anew.
          present(named('pat-ana'));
          Auth.guard('api').forgetUser();
          expect(
            await Auth.tokenGuard('api').tokenCan('*'),
            isTrue,
            reason: at,
          );
        });
      }
    });

    test('a guard keeping its token in the unnamed value', () async {
      await request(named('pat-ana'), () async {
        final state = AuthScope.state();
        final unnamed = Auth.guard('unnamed') as UnnamedTokenGuard;
        expect(await unnamed.key(), 'k');
        expect(await unnamed.id(), 77);
        final model = Slots(stored)..presented = named('pat-ana');
        for (final guard in guards) {
          expect(await readGuard(guard), model.read(guard), reason: guard);
        }
        expect(await unnamed.key(), 'k');
        expect(state.tokenOf('unnamed'), isNull);
        expect(await Auth.tokenGuard('partner').revokeCurrent(), 0);
        expect(await rows(), stored.rows);
        expect(await Auth.tokenGuard('api').revokeCurrent(), 1);
        expect(await rows(), stored.rows.difference({named('pat-ana').row}));
        // Dropped with the user of the guard that revoked; the guard that
        // keeps it there assigns it again when it resolves again.
        expect(state.token, isNot('k'));
        for (final guard in guards) {
          expect(state.tokenOf(guard), isNot('k'), reason: guard);
        }
        unnamed.forgetUser();
        expect(await unnamed.key(), 'k');
      }, headers: {'x-unnamed': 'k'});
    });

    test('forgetUser forgets the guard\'s own token only', () async {
      await request(named('pat-ana'), () async {
        final state = AuthScope.state();
        await Auth.guard('api').user();
        await Auth.guard('mobile').user();
        present(named('jwt-ana'));
        await Auth.guard('jwt').user();
        final api = state.tokenOf('api');
        final jwt = state.tokenOf('jwt');
        expect(api, isA<PersonalAccessToken>());
        expect(jwt, isA<JwtClaims>());
        Auth.guard('mobile').forgetUser();
        Auth.guard('partner').forgetUser();
        Auth.guard('sso').forgetUser();
        expect(state.tokenOf('mobile'), isNull);
        expect(state.tokenOf('api'), same(api));
        expect(state.tokenOf('jwt'), same(jwt));
        expect(await Auth.tokenGuard('api').tokenCan('*'), isTrue);
        expect(
          (await Auth.jwtGuard('jwt').claims())?.jti,
          named('jwt-ana').jti,
        );
      });
    });
  });

  group('a guard\'s token stays with the user it authenticated', () {
    Future<Member> member(String name) async =>
        (await Member.definition.query().where('name', name).first())!;

    /// The ways to make the member called `to` the user of `guard` for the
    /// rest of the request.
    final switches = <String, Future<void> Function(String guard, String to)>{
      'Auth.once': (guard, to) async {
        await DB.table('members').whereIn('name', ['Ana', 'Bo']).update({
          'password': await Hash.make('secret'),
        });
        expect(
          await Auth.once({'name': to, 'password': 'secret'}, guard: guard),
          isTrue,
        );
      },
      'Auth.onceUsingId': (guard, to) async {
        final id = (await member(to)).authIdentifier;
        final found = await Auth.onceUsingId<Member>(id, guard: guard);
        expect(found?.authIdentifier, id);
      },
      'Auth.setUser': (guard, to) async =>
          Auth.setUser(await member(to), guard: guard),
    };

    for (final MapEntry(key: how, value: switchTo) in switches.entries) {
      test('$how with another user on a token guard', () async {
        final ana = named('pat-ana');
        await request(ana, () async {
          final api = Auth.tokenGuard('api');
          final mobile = Auth.tokenGuard('mobile');
          expect(principalOf(await api.user()), ana.principal);
          expect(await api.tokenCan('*'), isTrue);
          expect(await mobile.tokenCan('*'), isTrue);
          present(named('jwt-ana'));
          final jwt = Auth.jwtGuard('jwt');
          expect((await jwt.claims())?.jti, named('jwt-ana').jti);

          await switchTo('api', 'Bo');
          expect(
            await Auth.id(guard: 'api'),
            (await member('Bo')).authIdentifier,
          );
          expect(held('api'), isNull);
          expect(await api.currentAccessToken(), isNull);
          for (final ability in askedAbilities) {
            expect(await api.tokenCan(ability), isFalse, reason: ability);
          }
          expect(await api.revokeCurrent(), 0);
          expect(await rows(), stored.rows);
          expect(await rows(), contains(ana.row));
          // The other guards keep their users and their tokens.
          expect(principalOf(await mobile.user()), ana.principal);
          expect((await mobile.currentAccessToken())?.name, 'pat-ana');
          expect(await mobile.tokenCan('*'), isTrue);
          expect((await jwt.claims())?.jti, named('jwt-ana').jti);
        });
        expect(await app.run(rows), stored.rows);
        await request(ana, () async {
          expect(await Auth.tokenGuard('api').tokenCan('*'), isTrue);
        });
      });

      test('$how with another user on a JWT guard', () async {
        final ana = named('jwt-ana');
        await request(named('pat-ana'), () async {
          final api = Auth.tokenGuard('api');
          expect(await api.tokenCan('*'), isTrue);
          present(ana);
          final jwt = Auth.jwtGuard('jwt');
          expect((await jwt.claims())?.jti, ana.jti);

          await switchTo('jwt', 'Bo');
          expect(
            await Auth.id(guard: 'jwt'),
            (await member('Bo')).authIdentifier,
          );
          expect(held('jwt'), isNull);
          expect(await jwt.claims(), isNull);
          await jwt.invalidate();
          expect(await denylist.contains(ana.jti!), isFalse);
          // The other guard keeps its user and its token.
          expect((await api.currentAccessToken())?.name, 'pat-ana');
          expect(await api.tokenCan('*'), isTrue);
          expect(await rows(), stored.rows);
        });
        expect(await denylist.contains(ana.jti!), isFalse);
        await request(ana, () async {
          expect((await Auth.jwtGuard('jwt').claims())?.jti, ana.jti);
        });
      });

      test('$how with the same user keeps the token', () async {
        await request(named('pat-ana'), () async {
          final api = Auth.tokenGuard('api');
          await api.user();
          present(named('jwt-ana'));
          final jwt = Auth.jwtGuard('jwt');
          await jwt.user();
          // Another object of the same user.
          await switchTo('api', 'Ana');
          await switchTo('jwt', 'Ana');
          expect((await api.currentAccessToken())?.name, 'pat-ana');
          expect(await api.tokenCan('*'), isTrue);
          expect((await jwt.claims())?.jti, named('jwt-ana').jti);
          expect(await api.revokeCurrent(), 1);
          expect(await rows(), stored.rows.difference({named('pat-ana').row}));
        });
      });
    }

    test('Auth.setUser(await Auth.user()) keeps the token', () async {
      await request(named('pat-ana'), () async {
        final api = Auth.tokenGuard('api');
        Auth.setUser((await Auth.user<Member>(guard: 'api'))!, guard: 'api');
        present(named('jwt-ana'));
        final jwt = Auth.jwtGuard('jwt');
        Auth.setUser((await Auth.user<Member>(guard: 'jwt'))!, guard: 'jwt');
        expect((await api.currentAccessToken())?.name, 'pat-ana');
        expect((await jwt.claims())?.jti, named('jwt-ana').jti);
      });
    });

    test('a token kept before the guard holds a user stays', () async {
      for (final askedFirst in [false, true]) {
        await request(named('nothing'), () async {
          final at = 'asked first: $askedFirst';
          final api = Auth.tokenGuard('api');
          final jwt = Auth.jwtGuard('jwt');
          if (askedFirst) {
            expect(await api.user(), isNull, reason: at);
            expect(await jwt.user(), isNull, reason: at);
          }
          final token = (await api.findToken(named('pat-ana').bearer!))!;
          final claims = await jwt.codec.verify(named('jwt-ana').bearer!);
          AuthScope.state()
            ..setToken('api', token)
            ..setToken('jwt', claims);
          final ana = await member('Ana');
          Auth.setUser(ana, guard: 'api');
          Auth.setUser(ana, guard: 'jwt');
          expect((await api.currentAccessToken())?.name, 'pat-ana', reason: at);
          expect((await jwt.claims())?.jti, named('jwt-ana').jti, reason: at);
        });
      }
    });

    test('a guard of the application forgets its own token only', () async {
      await request(named('nothing'), () async {
        final a = Auth.guard('key_a') as HeaderGuard;
        final b = Auth.guard('key_b') as HeaderGuard;
        expect(await a.key(), 'first:1');
        expect(await b.key(), 'second:1');
        a.setUser(Member()..setAttr('id', 1));
        expect(await a.key(), 'first:1', reason: 'the same user');
        a.setUser(Member()..setAttr('id', 2));
        expect(await a.id(), 2);
        expect(await a.key(), isNull);
        expect(await b.key(), 'second:1');
        expect(await b.id(), 1);
      }, headers: {'x-key_a': 'first:1', 'x-key_b': 'second:1'});
    });

    group('a user of another type with an equal authIdentifier', () {
      Future<Partner> acme() async {
        final partner = (await Partner.definition.query().first())!;
        expect(partner.authIdentifier, (await member('Ana')).authIdentifier);
        return partner;
      }

      test('on a token guard', () async {
        await request(named('pat-ana'), () async {
          final poly = Auth.tokenGuard('poly');
          expect(principalOf(await poly.user()), named('pat-ana').principal);
          expect(await poly.tokenCan('*'), isTrue);
          final partner = await acme();
          Auth.setUser(partner, guard: 'poly');
          expect(await poly.user(), same(partner));
          expect(held('poly'), isNull);
          expect(await poly.currentAccessToken(), isNull);
          expect(await poly.tokenCan('*'), isFalse);
          expect(await poly.revokeCurrent(), 0);
          expect(await rows(), stored.rows);
        });
      });

      test('on a JWT guard', () async {
        final ana = named('jwt-ana');
        await request(ana, () async {
          final jwt = Auth.jwtGuard('jwtpoly');
          expect((await jwt.claims())?.jti, ana.jti);
          Auth.setUser(await acme(), guard: 'jwtpoly');
          expect(await jwt.claims(), isNull);
          await jwt.invalidate();
          expect(await denylist.contains(ana.jti!), isFalse);
        });
      });

      test('of the same type is the same user', () async {
        await request(named('pat-ana'), () async {
          final poly = Auth.tokenGuard('poly');
          await poly.user();
          Auth.setUser(await member('Ana'), guard: 'poly');
          expect((await poly.currentAccessToken())?.name, 'pat-ana');
        });
      });
    });

    group('the value assigned to AuthState.token', () {
      test('a guard keeping its token there, set to another user', () async {
        await request(named('nothing'), () async {
          final unnamed = Auth.guard('unnamed') as UnnamedTokenGuard;
          expect(await unnamed.key(), 'k');
          unnamed.setUser(Member()..setAttr('id', 77));
          expect(await unnamed.key(), 'k', reason: 'the same user');
          unnamed.setUser(Member()..setAttr('id', 78));
          expect(await unnamed.id(), 78);
          expect(await unnamed.key(), isNull);
        }, headers: {'x-unnamed': 'k'});
      });

      test('assigned by the application, then Auth.setUser(other)', () async {
        await request(named('pat-ana'), () async {
          final state = AuthScope.state();
          Auth.manager.useForRequest('api');
          final api = Auth.tokenGuard('api');
          state.token = await api.currentAccessToken();
          expect(state.token, isA<PersonalAccessToken>());
          Auth.setUser(await member('Bo'));
          expect(await api.tokenCan('*'), isFalse);
          expect(state.token, isNull);
        });
      });
    });

    group('a model without a primary key', () {
      Member unsaved() => Member()..setAttr('name', 'New');

      test('replaces a user without reading its id', () async {
        await request(named('pat-ana'), () async {
          final api = Auth.tokenGuard('api');
          expect(await api.tokenCan('*'), isTrue);
          final user = unsaved();
          Auth.setUser(user, guard: 'api');
          expect(await api.user(), same(user));
          expect(await api.tokenCan('*'), isFalse);
          expect(held('api'), isNull);
        });
      });

      test('is the same user as itself only', () async {
        await request(named('nothing'), () async {
          final api = Auth.tokenGuard('api');
          final token = (await api.findToken(named('pat-ana').bearer!))!;
          AuthScope.state().setToken('api', token);
          final user = unsaved();
          Auth.setUser(user, guard: 'api');
          Auth.setUser(user, guard: 'api');
          expect(await api.tokenCan('*'), isTrue);
          Auth.setUser(unsaved(), guard: 'api');
          expect(await api.tokenCan('*'), isFalse);
          AuthScope.state().setToken('api', token);
          Auth.setUser(await member('Ana'), guard: 'api');
          expect(await api.tokenCan('*'), isFalse);
        });
      });
    });

    group('a user set while the guard resolves the request', () {
      for (final to in ['Bo', 'Ana']) {
        test('stays: $to', () async {
          await request(named('pat-ana'), () async {
            final guard = Auth.tokenGuard('gated');
            gated
              ..gate = Completer<void>()
              ..reached = Completer<void>();
            final resolving = guard.user();
            await gated.reached!.future;
            final user = await member(to);
            Auth.setUser(user, guard: 'gated');
            gated.gate!.complete();
            gated.gate = null;
            expect(await resolving, same(user));
            expect(await guard.user(), same(user));
            if (to == 'Bo') {
              expect(held('gated'), isNull);
              expect(await guard.tokenCan('*'), isFalse);
              expect(await guard.revokeCurrent(), 0);
              expect(await rows(), stored.rows);
            } else {
              expect((await guard.currentAccessToken())?.name, 'pat-ana');
            }
          });
        });
      }

      // As before per-guard tokens: of two resolves of one guard the answer
      // given last is the guard's, and the token is the one of that answer.
      test('a guest answered first, the resolve in flight after: its user, '
          'with its token', () async {
        await request(named('pat-ana'), () async {
          final guard = Auth.tokenGuard('gated');
          gated
            ..gate = Completer<void>()
            ..reached = Completer<void>();
          final resolving = guard.user();
          await gated.reached!.future;
          // The scope's request changes: the next ask answers a guest.
          present(named('nothing'));
          expect(await guard.user(), isNull);
          expect(held('gated'), isNull);
          gated.gate!.complete();
          gated.gate = null;
          final ana = named('pat-ana').principal;
          expect(principalOf(await resolving), ana);
          expect(principalOf(await guard.user()), ana);
          expect(held('gated'), 'pat-ana');
          expect((await guard.currentAccessToken())?.name, 'pat-ana');
          expect(await rows(), stored.rows);
        });
      });

      test('a guard keeping its token in the unnamed value', () async {
        await request(named('nothing'), () async {
          final guard = Auth.guard('gunnamed') as GatedUnnamedGuard;
          final gate = guard.gate = Completer<void>();
          final resolving = guard.user();
          final user = Member()..setAttr('id', 2);
          guard.setUser(user);
          gate.complete();
          expect(await resolving, same(user));
          expect(await guard.id(), 2);
          expect(AuthScope.state().token, isNull);
        }, headers: {'x-gunnamed': 'k:1'});
      });
    });

    test('forgetUser after another user: the request\'s user again', () async {
      await request(named('pat-ana'), () async {
        final api = Auth.tokenGuard('api');
        await api.user();
        Auth.setUser(await member('Bo'), guard: 'api');
        expect(await api.tokenCan('*'), isFalse);
        api.forgetUser();
        expect(principalOf(await api.user()), named('pat-ana').principal);
        expect(await api.tokenCan('*'), isTrue);
      });
    });
  });

  group('a guard that asks a guard of its own name decides', () {
    late TokenGuard<Member> inner;

    WrappingGuard wrapping({required bool setsFirst}) {
      inner = TokenGuard<Member>(
        name: 'wrapped',
        provider: ModelUserProvider<Member>(Member.definition),
      );
      return WrappingGuard(name: 'wrapped', inner: inner, setsFirst: setsFirst);
    }

    for (final setsFirst in [false, true]) {
      final how = setsFirst ? ', having set that user on itself' : '';

      test('the user of the guard it wraps$how: with its token', () async {
        final guard = wrapping(setsFirst: setsFirst);
        await request(named('pat-ana'), () async {
          expect(principalOf(await guard.user()), named('pat-ana').principal);
          expect(await guard.check(), isTrue);
          expect(held('wrapped'), 'pat-ana');
          expect((await inner.currentAccessToken())?.name, 'pat-ana');
        });
      });

      test('nobody$how: a guest, without the token', () async {
        final guard = wrapping(setsFirst: setsFirst);
        await request(named('pat-ana'), () async {
          expect(await guard.user(), isNull);
          expect(await guard.check(), isFalse);
          expect(await guard.user(), isNull, reason: 'asked again');
          expect(held('wrapped'), isNull);
          expect(await inner.user(), isNull);
          expect(await inner.currentAccessToken(), isNull);
          expect(await inner.tokenCan('*'), isFalse);
          expect(await inner.revokeCurrent(), 0);
        }, headers: {'x-refuse': '1'});
      });

      test('another user$how: that user, without the token', () async {
        final guard = wrapping(setsFirst: setsFirst);
        final bo = await app.run(
          () async =>
              (await Member.definition.query().where('name', 'Bo').first())!,
        );
        await request(named('pat-ana'), () async {
          expect(principalOf(await guard.user()), principalOf(bo));
          expect(principalOf(await guard.user()), principalOf(bo));
          expect(held('wrapped'), isNull);
          expect(principalOf(await inner.user()), principalOf(bo));
          expect(await inner.currentAccessToken(), isNull);
          expect(await inner.tokenCan('*'), isFalse);
          expect(await inner.revokeCurrent(), 0);
        }, headers: {'x-as': '${bo.authIdentifier}'});
      });
    }

    test('a request without a token: a guest', () async {
      final guard = wrapping(setsFirst: false);
      await request(named('nothing'), () async {
        expect(await guard.user(), isNull);
        expect(held('wrapped'), isNull);
      });
    });
  });

  group('inside a resolve and beside it', () {
    Future<Member> member(String name) async =>
        (await Member.definition.query().where('name', name).first())!;

    TokenGuard<Member> inner() => TokenGuard<Member>(
      name: 'wrapped',
      provider: ModelUserProvider<Member>(Member.definition),
    );

    Object? token() => AuthScope.state().tokenOf('wrapped');

    test('a user set and forgotten beside the resolve, then a refusal: a '
        'guest, without the token of the guard it asked', () async {
      final asked = inner();
      final gate = Completer<void>();
      final reached = Completer<void>();
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          reached.complete();
          await gate.future;
          await asked.user();
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        final bo = await member('Bo');
        final resolving = guard.user();
        await reached.future;
        guard
          ..setUser(bo)
          ..forgetUser();
        gate.complete();
        expect(await resolving, isNull);
        expect(await guard.user(), isNull);
        expect(token(), isNull);
        expect(await asked.currentAccessToken(), isNull);
      });
    });

    test('a user the guard sets on itself, another set beside it, then a '
        'refusal: the user set beside it, without a token', () async {
      final asked = inner();
      final gate = Completer<void>();
      final reached = Completer<void>();
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          self.setUser((await asked.user())!);
          reached.complete();
          await gate.future;
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        final bo = await member('Bo');
        final resolving = guard.user();
        await reached.future;
        guard.setUser(bo);
        gate.complete();
        expect(await resolving, same(bo));
        expect(await guard.user(), same(bo));
        expect(token(), isNull);
      });
    });

    test('a user set beside the resolve, then the guard sets one on itself '
        'and refuses: a guest, the last word is the guard\'s', () async {
      final asked = inner();
      final gate = Completer<void>();
      final reached = Completer<void>();
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          final real = (await asked.user())!;
          reached.complete();
          await gate.future;
          self.setUser(real);
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        final bo = await member('Bo');
        final resolving = guard.user();
        await reached.future;
        guard.setUser(bo);
        gate.complete();
        expect(await resolving, isNull);
        expect(await guard.user(), isNull);
        expect(token(), isNull);
        expect(await asked.currentAccessToken(), isNull);
      });
    });

    test('a guard asked and not waited for: the refusal stands when its '
        'answer comes in', () async {
      final asked = inner();
      late Future<Member?> late_;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          late_ = asked.user();
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        expect(await guard.user(), isNull);
        expect(await late_, isNull);
        expect(await guard.user(), isNull);
        expect(await asked.user(), isNull);
        expect(token(), isNull);
        expect(await asked.tokenCan('*'), isFalse);
      });
    });

    test('a token of its own stays with its answer, whoever the guard it '
        'asked answered', () async {
      for (final label in ['pat-ana', 'nothing']) {
        final asked = inner();
        final guard = ScriptGuard(
          name: 'wrapped',
          script: (self, request) async {
            await asked.user();
            AuthScope.state().setToken(self.name, 'own');
            return member('Bo');
          },
        );
        await request(named(label), () async {
          expect(principalOf(await guard.user()), 'Member#2', reason: label);
          expect(token(), 'own', reason: label);
        });
      }
    });

    test('a token of its own goes with a refusal', () async {
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          AuthScope.state().setToken(self.name, 'own');
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        expect(await guard.user(), isNull);
        expect(token(), isNull);
      });
    });

    test('a guard of another name, asked inside the resolve, sets the user: '
        'still inside, so the refusal stands', () async {
      late ScriptGuard guard;
      final other = ScriptGuard(
        name: 'other',
        script: (self, request) async {
          guard.setUser(await member('Bo'));
          return null;
        },
      );
      guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          await other.user();
          return null;
        },
      );
      await request(named('nothing'), () async {
        expect(await guard.user(), isNull);
        expect(await guard.user(), isNull);
      });
    });

    test(
      'code of a resolve that has returned is beside the next one',
      () async {
        late void Function() later;
        final gate = Completer<void>();
        final reached = Completer<void>();
        await request(named('nothing'), () async {
          final bo = await member('Bo');
          final ana = await member('Ana');
          final first = ScriptGuard(
            name: 'wrapped',
            script: (self, request) async {
              later = Zone.current.bindCallback(() => self.setUser(bo));
              return null;
            },
          );
          expect(await first.user(), isNull);
          first.forgetUser();
          final second = ScriptGuard(
            name: 'wrapped',
            script: (self, request) async {
              reached.complete();
              await gate.future;
              return ana;
            },
          );
          final resolving = second.user();
          await reached.future;
          later();
          gate.complete();
          expect(await resolving, same(bo));
        });
      },
    );

    test('a scope opened inside a resolve has resolves of its own', () async {
      final gate = Completer<void>();
      final reached = Completer<void>();
      Member? inside;
      late Member bo;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          inside = await app.run(() async {
            Container.current.currentScope!.put<Request>(request);
            bo = await member('Bo');
            final ana = await member('Ana');
            final slow = ScriptGuard(
              name: 'wrapped',
              script: (self, request) async {
                reached.complete();
                await gate.future;
                return ana;
              },
            );
            final resolving = slow.user();
            await reached.future;
            // Beside the resolve of this scope, whatever runs around it.
            slow.setUser(bo);
            gate.complete();
            return resolving;
          }, scope: 'request');
          return null;
        },
      );
      await request(named('nothing'), () async {
        expect(await guard.user(), isNull);
      });
      expect(inside, same(bo));
    });

    test('asked again from code a returned resolve left behind: a resolve '
        'of its own, and the refusal stands', () async {
      final asked = inner();
      late Future<Member?> Function() again;
      late ScriptGuard guard;
      guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          again = Zone.current.bindCallback(() => guard.user());
          await asked.user();
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        expect(await guard.user(), isNull);
        guard.forgetUser();
        expect(await again(), isNull);
        expect(await guard.user(), isNull);
        expect(token(), isNull);
        expect(await asked.currentAccessToken(), isNull);
      });
    });

    test('a guard asked and not waited for, after its asker\'s answer was '
        'forgotten: its answer is nobody\'s, and is not kept', () async {
      final asked = inner();
      late Future<Member?> late_;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          late_ = asked.user();
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        expect(await guard.user(), isNull);
        guard.forgetUser();
        expect(await late_, isNull);
        expect(AuthScope.state().resolved, isNot(contains('wrapped')));
        expect(token(), isNull);
      });
    });

    test('a guard of another name, asked and not waited for, keeps its own '
        'answer', () async {
      late Future<Member?> late_;
      final other = ScriptGuard(
        name: 'other',
        script: (self, request) async {
          await Future<void>.delayed(Duration.zero);
          return member('Bo');
        },
      );
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          late_ = other.user();
          return null;
        },
      );
      await request(named('nothing'), () async {
        expect(await guard.user(), isNull);
        expect(principalOf(await late_), 'Member#2');
        expect(principalOf(await other.user()), 'Member#2');
      });
    });

    test('three guards of one name, each waiting for the next: every one '
        'decides', () async {
      for (final refuses in ['nobody', 'middle', 'outer']) {
        final asked = inner();
        final middle = ScriptGuard(
          name: 'wrapped',
          script: (self, request) async {
            final user = await asked.user();
            return refuses == 'middle' ? null : user;
          },
        );
        final outer = ScriptGuard(
          name: 'wrapped',
          script: (self, request) async {
            final user = await middle.user();
            return refuses == 'outer' ? null : user;
          },
        );
        await request(named('pat-ana'), () async {
          final user = await outer.user();
          if (refuses == 'nobody') {
            expect(principalOf(user), 'Member#1');
            expect(held('wrapped'), 'pat-ana');
          } else {
            expect(user, isNull, reason: refuses);
            expect(await outer.user(), isNull, reason: refuses);
            expect(token(), isNull, reason: refuses);
          }
        });
      }
    });

    test('a guard in a scope opened inside a resolve that has returned '
        'decides for its own scope', () async {
      final gate = Completer<void>();
      late Future<Member?> inScope;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          inScope = app.run(() async {
            Container.current.currentScope!.put<Request>(request);
            final asked = inner();
            final wrapper = ScriptGuard(
              name: 'wrapped',
              script: (self, request) async {
                await gate.future;
                await asked.user();
                return null;
              },
            );
            return wrapper.user();
          }, scope: 'request');
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        expect(await guard.user(), isNull);
        gate.complete();
        expect(await inScope, isNull);
      });
    });

    test('a user set from inside the resolve of a guard of another name is '
        'set beside this guard\'s resolve, and stays', () async {
      final gate = Completer<void>();
      final reached = Completer<void>();
      await request(named('nothing'), () async {
        final bo = await member('Bo');
        final slow = ScriptGuard(
          name: 'other',
          script: (self, request) async {
            reached.complete();
            await gate.future;
            return member('Ana');
          },
        );
        final setter = ScriptGuard(
          name: 'wrapped',
          script: (self, request) async {
            slow.setUser(bo);
            return null;
          },
        );
        final resolving = slow.user();
        await reached.future;
        expect(await setter.user(), isNull);
        gate.complete();
        expect(await resolving, same(bo));
      });
    });

    test('the token of a guard asked two resolves deep goes with another '
        'user, also when the user in between was dropped', () async {
      final asked = inner();
      final middle = ScriptGuard(
        name: 'wrapped',
        script: (self, request) => asked.user(),
      );
      final outer = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          await middle.user();
          // As a guard that implements Guard itself may: drop the user.
          AuthScope.state()
            ..users.remove('wrapped')
            ..resolved.remove('wrapped');
          return member('Bo');
        },
      );
      await request(named('pat-ana'), () async {
        expect(principalOf(await outer.user()), 'Member#2');
        expect(token(), isNull);
      });
    });

    test('two resolves side by side answering one user: the token the first '
        'answer kept stays with the second', () async {
      final gate = Completer<void>();
      final reached = Completer<void>();
      var asked = 0;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          if (asked++ == 0) {
            reached.complete();
            await gate.future;
            return member('Ana');
          }
          AuthScope.state().setToken(self.name, 'second');
          return member('Ana');
        },
      );
      await request(named('nothing'), () async {
        final first = guard.user();
        await reached.future;
        expect(principalOf(await guard.user()), 'Member#1');
        gate.complete();
        expect(principalOf(await first), 'Member#1');
        expect(token(), 'second');
      });
    });

    test('a user and a token set beside the resolve both stay', () async {
      final gate = Completer<void>();
      final reached = Completer<void>();
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          reached.complete();
          await gate.future;
          return member('Ana');
        },
      );
      await request(named('nothing'), () async {
        final bo = await member('Bo');
        final resolving = guard.user();
        await reached.future;
        guard.setUser(bo);
        AuthScope.state().setToken('wrapped', 'beside');
        gate.complete();
        expect(await resolving, same(bo));
        expect(token(), 'beside');
      });
    });

    test('a user set beside two resolves: each leaves the token the other '
        'kept, and drops its own', () async {
      final gates = [Completer<void>(), Completer<void>()];
      final reached = [Completer<void>(), Completer<void>()];
      var asked = 0;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          final turn = asked++;
          if (turn == 1) {
            AuthScope.state().setToken(self.name, 'second');
          }
          reached[turn].complete();
          await gates[turn].future;
          return member('Ana');
        },
      );
      await request(named('nothing'), () async {
        final bo = await member('Bo');
        final first = guard.user();
        await reached[0].future;
        final second = guard.user();
        await reached[1].future;
        guard.setUser(bo);
        expect(token(), 'second');
        gates[0].complete();
        expect(await first, same(bo));
        expect(token(), 'second', reason: 'kept by the other resolve');
        gates[1].complete();
        expect(await second, same(bo));
        expect(token(), isNull, reason: 'kept by this resolve, for Ana');
      });
    });

    test('a user set beside the resolve and then dropped by other code: the '
        'guard\'s refusal stands', () async {
      final asked = inner();
      final gate = Completer<void>();
      final reached = Completer<void>();
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          reached.complete();
          await gate.future;
          await asked.user();
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        final bo = await member('Bo');
        final resolving = guard.user();
        await reached.future;
        guard.setUser(bo);
        // As a guard that implements Guard itself may: drop the user.
        AuthScope.state()
          ..users.remove('wrapped')
          ..resolved.remove('wrapped');
        gate.complete();
        expect(await resolving, isNull);
        expect(await guard.user(), isNull);
        expect(token(), isNull);
      });
    });

    test('a user set beside the resolve and then replaced by other code: '
        'the guard\'s refusal stands', () async {
      final gate = Completer<void>();
      final reached = Completer<void>();
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          reached.complete();
          await gate.future;
          return null;
        },
      );
      await request(named('nothing'), () async {
        final bo = await member('Bo');
        final resolving = guard.user();
        await reached.future;
        guard.setUser(bo);
        // As a guard that implements Guard itself may: write the user.
        AuthScope.state().users['wrapped'] = await member('Ana');
        gate.complete();
        expect(await resolving, isNull);
        expect(await guard.user(), isNull);
      });
    });

    test('three guards of one name, the outermost not waiting: the guard '
        'the middle one asks is left behind with it', () async {
      final asked = inner();
      late Future<Member?> late_;
      final middle = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          await asked.user();
          return null;
        },
      );
      final outer = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          late_ = middle.user();
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        expect(await outer.user(), isNull);
        expect(await late_, isNull);
        expect(await outer.user(), isNull);
        expect(await asked.user(), isNull);
        expect(token(), isNull);
      });
    });

    test('three guards of one name, the middle one not waiting: the '
        'outermost still reads the middle one\'s refusal', () async {
      final asked = inner();
      late Future<Member?> late_;
      final middle = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          late_ = asked.user();
          return null;
        },
      );
      final outer = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          await middle.user();
          await late_;
          return middle.user();
        },
      );
      await request(named('pat-ana'), () async {
        expect(await outer.user(), isNull);
        expect(token(), isNull);
      });
    });

    test('a guard left behind that resolves the user its asker answered: '
        'that user, and the token it kept stays', () async {
      final asked = inner();
      late Future<Member?> late_;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          late_ = asked.user();
          return member('Ana');
        },
      );
      await request(named('pat-ana'), () async {
        expect(principalOf(await guard.user()), 'Member#1');
        expect(principalOf(await late_), 'Member#1');
        expect(held('wrapped'), 'pat-ana');
      });
    });

    test('a guard left behind that resolves another user: it answers the '
        'request\'s user, and leaves the token its asker kept', () async {
      late Future<Member?> late_;
      final slow = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          await Future<void>.delayed(Duration.zero);
          return member('Ana');
        },
      );
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          late_ = slow.user();
          AuthScope.state().setToken(self.name, 'own');
          return member('Bo');
        },
      );
      await request(named('nothing'), () async {
        expect(principalOf(await guard.user()), 'Member#2');
        expect(principalOf(await late_), 'Member#2');
        expect(principalOf(await guard.user()), 'Member#2');
        expect(token(), 'own');
      });
    });

    test('the very user set beside the resolve, set again by the guard on '
        'itself before it refuses: the refusal stands', () async {
      final gate = Completer<void>();
      final reached = Completer<void>();
      late Member bo;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          reached.complete();
          await gate.future;
          self.setUser(bo);
          return null;
        },
      );
      await request(named('nothing'), () async {
        bo = await member('Bo');
        final resolving = guard.user();
        await reached.future;
        guard.setUser(bo);
        gate.complete();
        expect(await resolving, isNull);
        expect(await guard.user(), isNull);
      });
    });

    test('a guard asked inside a returned resolve of another name is not '
        'left behind, nor is the guard it asks', () async {
      final asked = inner();
      late Future<Member?> late_;
      final wrapper = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          await Future<void>.delayed(Duration.zero);
          return asked.user();
        },
      );
      final other = ScriptGuard(
        name: 'other',
        script: (self, request) async {
          late_ = wrapper.user();
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        expect(await other.user(), isNull);
        expect(principalOf(await late_), 'Member#1');
        expect(principalOf(await wrapper.user()), 'Member#1');
        expect(held('wrapped'), 'pat-ana');
      });
    });

    test('four guards of one name, the outermost not waiting: all three '
        'below it are left behind', () async {
      final asked = inner();
      late Future<Member?> late_;
      final third = ScriptGuard(
        name: 'wrapped',
        script: (self, request) => asked.user(),
      );
      final second = ScriptGuard(
        name: 'wrapped',
        script: (self, request) => third.user(),
      );
      final outer = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          late_ = second.user();
          return null;
        },
      );
      await request(named('pat-ana'), () async {
        expect(await outer.user(), isNull);
        expect(await late_, isNull);
        expect(await outer.user(), isNull);
        expect(token(), isNull);
      });
    });

    test('a user answered first, a guest in flight after: a guest, without '
        'the token of the first answer', () async {
      final gate = Completer<void>();
      final reached = Completer<void>();
      var asked = 0;
      final guard = ScriptGuard(
        name: 'wrapped',
        script: (self, request) async {
          if (asked++ == 0) {
            reached.complete();
            await gate.future;
            return null;
          }
          AuthScope.state().setToken(self.name, 'second');
          return member('Ana');
        },
      );
      await request(named('nothing'), () async {
        final guest = guard.user();
        await reached.future;
        // The second resolve starts while the first is in flight.
        final user = guard.user();
        expect(principalOf(await user), 'Member#1');
        expect(token(), 'second');
        gate.complete();
        expect(await guest, isNull);
        expect(await guard.user(), isNull);
        expect(token(), isNull);
      });
    });
  });

  group('registering a guard', () {
    /// A manager of its own, and what it was warned about.
    (AuthManager, List<String>) manager() {
      final warnings = <String>[];
      return (
        AuthManager(const AuthConfig(), onWarning: warnings.add),
        warnings,
      );
    }

    Matcher naming(List<String> parts) =>
        allOf([for (final part in parts) contains(part)]);

    test('under a name other than its own is kept, and warned about', () {
      final (auth, warnings) = manager();
      final guard = HeaderGuard(name: 'key_a');
      auth.register('key_c', guard);
      expect(auth.guard('key_c'), same(guard));
      expect(auth.guardNames, ['key_c']);
      expect(warnings, [
        naming(['[key_a]', '[key_c]', 'HeaderGuard', '1.28.0 refuses']),
      ]);
      // Under its own name there is nothing to say.
      auth.register('fresh', HeaderGuard(name: 'fresh'));
      expect(auth.guardNames, ['key_c', 'fresh']);
      expect(warnings, hasLength(1));
    });

    test('with the name of a registered guard replaces it, and is warned '
        'about', () {
      final (auth, warnings) = manager();
      final members = ModelUserProvider<Member>(Member.definition);
      final first = auth.token<Member>('api', members);
      expect(auth.guard('api'), same(first));
      expect(warnings, isEmpty);

      final second = HeaderGuard(name: 'api');
      auth.register('api', second);
      expect(auth.guard('api'), same(second));
      expect(auth.guardNames, ['api']);
      expect(warnings, [
        naming([
          '[api]',
          'HeaderGuard',
          'TokenGuard<Member>',
          'replaces',
          '1.28.0 refuses',
        ]),
      ]);

      // The same guard again changes nothing, and says nothing.
      auth.register('api', second);
      expect(auth.guard('api'), same(second));
      expect(warnings, hasLength(1));

      // The helpers register as `register` does.
      final third = auth.token<Member>('api', members, table: 'vault_tokens');
      expect(auth.guard('api'), same(third));
      expect(auth.guardNames, ['api']);
      expect(warnings, hasLength(2));
      expect(
        warnings.last,
        naming(['[api]', 'TokenGuard<Member>', 'HeaderGuard', 'replaces']),
      );
    });

    test('under another name that is taken: both warnings', () {
      final (auth, warnings) = manager();
      auth.register('one', HeaderGuard(name: 'one'));
      final other = HeaderGuard(name: 'two');
      auth.register('one', other);
      expect(auth.guard('one'), same(other));
      expect(warnings, [
        naming(['[two]', 'registered as [one]']),
        naming(['[one]', 'replaces']),
      ]);
    });

    test('the same guard under the same name again: nothing more', () {
      final (auth, warnings) = manager();
      final guard = HeaderGuard(name: 'two');
      auth.register('one', guard);
      expect(warnings, hasLength(1));
      auth
        ..register('one', guard)
        ..register('one', guard);
      expect(auth.guard('one'), same(guard));
      expect(warnings, hasLength(1));
    });

    test('jwt and viaRequest register as register does', () {
      final warnings = <String>[];
      final auth = AuthManager(
        const AuthConfig(),
        appKey: Encrypter.generateKey(),
        onWarning: warnings.add,
      );
      final members = ModelUserProvider<Member>(Member.definition);
      auth
        ..jwt<Member>('sso', members)
        ..viaRequest<Member>('key', (request) => null);
      expect(warnings, isEmpty);

      final jwt = auth.jwt<Member>('key', members);
      expect(auth.guard('key'), same(jwt));
      expect(warnings, [
        naming(['[key]', 'JwtGuard<Member>', 'ClosureGuard<Member>']),
      ]);
      final closure = auth.viaRequest<Member>('sso', (request) => null);
      expect(auth.guard('sso'), same(closure));
      expect(warnings, hasLength(2));
      expect(
        warnings.last,
        naming(['[sso]', 'ClosureGuard<Member>', 'JwtGuard<Member>']),
      );
      expect(auth.guardNames, ['sso', 'key']);
    });

    test('a guard whose name cannot be read is registered all the same', () {
      final (auth, warnings) = manager();
      final guard = NamelessGuard();
      auth.register('odd', guard);
      expect(auth.guard('odd'), same(guard));
      expect(warnings, isEmpty);
      final other = NamelessGuard();
      auth.register('odd', other);
      expect(auth.guard('odd'), same(other));
      expect(warnings, [
        naming(['[odd]', 'NamelessGuard', 'replaces']),
      ]);
      // Without onWarning the name is not looked at.
      final silent = AuthManager(const AuthConfig())..register('odd', guard);
      expect(silent.guard('odd'), same(guard));
    });

    test('a manager without onWarning keeps both, silently', () {
      final auth = AuthManager(const AuthConfig());
      final last = HeaderGuard(name: 'one');
      auth
        ..register('one', HeaderGuard(name: 'two'))
        ..register('one', last);
      expect(auth.guard('one'), same(last));
      expect(auth.guardNames, ['one']);
    });

    test('a guard registered under another name answers when asked by that '
        'name, and keeps its user and token under its own', () async {
      final guard = HeaderGuard(name: 'real');
      (await app.run(() async => Auth.manager)).register('alias', guard);
      await app.run(() async {
        Container.current.currentScope!.put<Request>(
          Request.fake(method: 'GET', path: '/', headers: {'x-real': 'k:7'}),
        );
        final auth = Auth.manager;
        expect(auth.guard('alias'), same(guard));
        expect((await auth.guard('alias').user())?.authIdentifier, 7);
        final state = AuthScope.state();
        expect(state.tokenOf('real'), 'k:7');
        expect(state.tokenOf('alias'), isNull);
        expect(state.users.keys, contains('real'));
        expect(state.users.keys, isNot(contains('alias')));
        // The deprecated value reads the active guard's token by the name the
        // guard is registered as: null here, so ask the guard.
        auth.useForRequest('alias');
        expect(state.token, isNull);
        expect(await guard.key(), 'k:7');
      }, scope: 'request');
    });

    test(
      'at boot, the application starts and logs each as a warning',
      () async {
        Future<List<String>> warned(
          void Function(AuthManager auth) configure,
        ) async {
          final log = MemoryHandler();
          final other =
              Application.configure(basePath: Directory.systemTemp.path)
                  .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
                  .withProviders([SpyLog(log)])
                  .withAuth(configure)
                  .create();
          await other.boot();
          final guards = await other.run(
            () async => Auth.manager.guardNames.toList(),
          );
          await other.shutdown();
          expect(guards, ['one']);
          return [
            for (final record in log.matching(LogLevel.warning, 'Auth guard'))
              record.message,
          ];
        }

        expect(
          await warned(
            (auth) => auth.register('one', HeaderGuard(name: 'two')),
          ),
          [
            naming(['[two]', 'registered as [one]', '1.28.0 refuses']),
          ],
        );
        expect(
          await warned(
            (auth) => auth
              ..register('one', HeaderGuard(name: 'one'))
              ..register('one', HeaderGuard(name: 'one')),
          ),
          [
            naming(['[one]', 'replaces', '1.28.0 refuses']),
          ],
        );
        expect(
          await warned(
            (auth) => auth.register('one', HeaderGuard(name: 'one')),
          ),
          isEmpty,
        );
      },
    );
  });

  group('over HTTP', () {
    Future<(int, Object?)> send(
      Credential credential,
      String path, {
      String method = 'GET',
    }) async {
      final response = await app.handle(
        requestWith(credential, method: method, path: path),
      );
      final text = await response.bodyText();
      Object? json;
      try {
        json = text.isEmpty ? null : jsonDecode(text);
      } on FormatException {
        json = text;
      }
      return (response.status, json);
    }

    test('auth:<guard>: every guard answers from its own token', () async {
      for (final credential in credentials) {
        for (final route in [...guards, null]) {
          final path = route == null ? '/any' : '/as/$route';
          final model = Slots(stored)..presented = credential;
          final passes = model.authenticate(route == null ? guards : [route]);
          final (status, json) = await send(credential, path);
          final at = '$credential on $path';
          expect(status, passes ? 200 : 401, reason: at);
          if (passes) {
            expect(json, model.report(), reason: at);
          }
        }
        final (status, json) = await send(credential, '/open');
        final model = Slots(stored)..presented = credential;
        expect(status, 200, reason: '$credential');
        expect(json, model.report(), reason: '$credential on /open');
      }
      // Nothing was deleted or revoked by reading.
      await request(
        named('nothing'),
        () => expectState(Slots(stored), 'after'),
      );
    });

    test('one bearer token over HTTP, two guards that accept it', () async {
      final (status, json) = await send(named('pat-bo'), '/as/mobile');
      expect(status, 200);
      final body = json! as Map<String, Object?>;
      expect(body['active'], 'mobile');
      for (final guard in ['api', 'mobile']) {
        final read = body[guard]! as Map<String, Object?>;
        expect(read['user'], named('pat-bo').principal, reason: guard);
        expect(read['token'], 'pat-bo', reason: guard);
        expect(read['can read'], isTrue, reason: guard);
        expect(read['can *'], isFalse, reason: guard);
      }
      for (final guard in ['partner', 'vault']) {
        final read = body[guard]! as Map<String, Object?>;
        expect(read['user'], isNull, reason: guard);
        expect(read['token'], isNull, reason: guard);
        expect(read['can read'], isFalse, reason: guard);
      }
    });

    test('an ability middleware reads the named guard\'s token', () async {
      final expected = <String, int>{
        'nothing': 401,
        'garbage': 401,
        'pat-orphan': 401,
        'pat-expired': 401,
        'pat-revoked': 401,
        'jwt-orphan': 401,
        // Every ability, of another guard's token.
        'pat-ana': 403,
        'pat-bo': 403,
        'pat-acme': 200,
        'vault-bo': 403,
        'vault-ana': 403,
        'jwt-ana': 403,
        'jwt-bo': 403,
        'sso-acme': 403,
      };
      for (final credential in credentials) {
        final (status, _) = await send(credential, '/partner/reports');
        expect(status, expected[credential.label], reason: '$credential');
      }
    });

    test('an ability middleware reads the active guard\'s token', () async {
      final expected = <String, int>{
        'nothing': 401,
        'garbage': 401,
        'pat-orphan': 401,
        'pat-expired': 401,
        'pat-revoked': 401,
        'jwt-orphan': 401,
        'pat-ana': 200,
        'pat-bo': 200,
        'pat-acme': 403,
        'vault-bo': 403,
        'vault-ana': 200,
        // No token guard authenticated.
        'jwt-ana': 403,
        'jwt-bo': 403,
        'sso-acme': 403,
      };
      for (final credential in credentials) {
        final model = Slots(stored)..presented = credential;
        final passes =
            model.authenticate(guards) &&
            (model.resolve(model.unnamedTokenGuard)?.can('read') ?? false);
        final (status, _) = await send(credential, '/reports');
        expect(status, expected[credential.label], reason: '$credential');
        expect(status == 200, passes, reason: '$credential: the model agrees');
      }
    });

    test('revoking on a guard deletes that guard\'s token only', () async {
      for (final label in labels) {
        for (final revoked in guards) {
          await seed();
          final credential = named(label);
          final at = '$credential, revoke on $revoked';
          final model = Slots(stored)..presented = credential;
          final passes = model.authenticate(guards);
          final (status, json) = await send(
            credential,
            '/revoke/$revoked',
            method: 'POST',
          );
          expect(status, passes ? 200 : 401, reason: at);
          if (passes) {
            final deleted = model.revoke(revoked);
            expect(json, {
              'deleted': deleted,
              'report': model.report(),
            }, reason: at);
          }
          await request(named('nothing'), () => expectState(Slots(stored), at));

          final next = Slots(stored)..presented = credential;
          final still = next.authenticate(guards);
          final (again, after) = await send(credential, '/any');
          expect(again, still ? 200 : 401, reason: '$at: next request');
          if (still) {
            expect(after, next.report(), reason: '$at: next request');
          }
        }
      }
    });
  });

  test(
    'random guard calls on one request match a slot for each guard',
    () async {
      const sequences = 400;
      const steps = 50;
      // What the sequences reached, so that they cannot pass by asking
      // nothing: a guard asked or revoked while only other guards held a
      // token, a guard revoking its own, several credentials held at once.
      var askedBesideOthers = 0;
      var revokedBesideOthers = 0;
      var revokedOwn = 0;
      var severalHeld = 0;
      for (var seedOf = 0; seedOf < sequences; seedOf++) {
        await seed();
        final random = Random(seedOf);
        final log = <String>[];
        await request(named('nothing'), () async {
          final model = Slots(stored);
          for (var step = 0; step < steps; step++) {
            bool othersOnly(String asked) =>
                model.resolve(asked) == null &&
                model.slot.values.nonNulls.isNotEmpty;
            // Half of the time a guard that accepts what the request
            // carries, so that guards do authenticate.
            final accepting = model.presented.guards.toList();
            final guard = accepting.isNotEmpty && random.nextBool()
                ? accepting[random.nextInt(accepting.length)]
                : guards[random.nextInt(guards.length)];
            final String did;
            switch (random.nextInt(12)) {
              case 0 || 1:
                // Mostly somebody's.
                final pool = random.nextInt(5) == 0 ? nobodys() : real();
                final credential = pool[random.nextInt(pool.length)];
                present(credential);
                model.presented = credential;
                did = 'present $credential';
              case 2 || 3:
                await Auth.guard(guard).user();
                model.resolve(guard);
                did = 'user $guard';
              case 4 || 5 || 6 || 7:
                did = 'ask $guard';
                askedBesideOthers += othersOnly(guard) ? 1 : 0;
                await expectGuard(model, guard, 'seed $seedOf: $log, $did');
              case 8:
                did = 'revoke $guard';
                revokedBesideOthers += othersOnly(guard) ? 1 : 0;
                revokedOwn += model.resolve(guard) != null ? 1 : 0;
                await expectRevoke(model, guard, 'seed $seedOf: $log, $did');
              case 9:
                Auth.guard(guard).forgetUser();
                model.forget(guard);
                did = 'forget $guard';
              case 10:
                Auth.manager.useForRequest(guard);
                model.active = guard;
                did = 'activate $guard';
              default:
                // The readers without a guard's name: the active guard's.
                did = 'ask unnamed';
                final own = model.resolve(model.unnamedTokenGuard);
                expect(
                  (await Auth.tokenGuard().currentAccessToken())?.name,
                  own?.label,
                  reason: 'seed $seedOf: $log, $did',
                );
                final claims = model.resolve(model.unnamedJwtGuard);
                expect(
                  (await Auth.jwtGuard().claims())?.jti,
                  claims?.jti,
                  reason: 'seed $seedOf: $log, $did',
                );
            }
            log.add(did);
            await expectState(model, 'seed $seedOf: $log');
            severalHeld += model.slot.values.nonNulls.toSet().length > 1
                ? 1
                : 0;
          }
        });
      }
      expect(askedBesideOthers, greaterThan(1000));
      expect(revokedBesideOthers, greaterThan(250));
      expect(revokedOwn, greaterThan(200));
      expect(severalHeld, greaterThan(1000));
    },
  );
}
