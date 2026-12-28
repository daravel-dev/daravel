// Code samples of the security and HTTP pages of the guide (auth.md,
// feature-flags.md, http-client.md, broadcasting.md). Regions marked
// `#region name` are copied into the guides by
// `dart run tool/docs/generate.dart`, so they compile, and the tests below
// run them.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password', 'is_editor', 'is_admin'],
    casts: {'is_editor': Cast.boolean, 'is_admin': Cast.boolean},
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static Future<User> create(Map<String, Object?> attributes) =>
      definition.query().create(attributes);

  int get id => getAttr('id');
  String get name => getAttr('name');
  String get email => getAttr('email');
  bool get isEditor => getAttr('is_editor');
  bool get isAdmin => getAttr('is_admin');
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['user_id', 'title'],
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static Future<Post> create(Map<String, Object?> attributes) =>
      definition.query().create(attributes);

  int get userId => getAttr('user_id');
}

final class Order extends Model {
  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    fillable: ['user_id'],
  );

  @override
  ModelDefinition<Order> get modelDefinition => Order.definition;

  static Future<Order?> find(Object id) => definition.query().find(id);
  static Future<Order> findOrFail(Object id) =>
      definition.query().findOrFail(id);
  static Future<Order> create(Map<String, Object?> attributes) =>
      definition.query().create(attributes);

  int get id => getAttr('id');
  int get userId => getAttr('user_id');
}

/// A feature scope other than the user (Pennant's `Feature::for($team)`).
final class Team extends Model {
  static final ModelDefinition<Team> definition = ModelDefinition<Team>(
    table: 'teams',
    factory: Team.new,
  );

  @override
  ModelDefinition<Team> get modelDefinition => Team.definition;
}

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_security_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email').unique();
      table.string('password');
      table.boolean('is_editor').defaultTo(false);
      table.boolean('is_admin').defaultTo(false);
      table.timestamps();
    });
    await schema.create('posts', (table) {
      table.id();
      table.foreignId('user_id');
      table.string('title');
      table.timestamps();
    });
    await schema.create('orders', (table) {
      table.id();
      table.foreignId('user_id');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('orders');
    await schema.dropIfExists('posts');
    await schema.dropIfExists('users');
  }
}

// #region auth-token
// lib/app/http/controllers/token_controller.dart
final class TokenController {
  Future<Object?> store(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    final user = await Auth.retrieveByCredentials<User>({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (user == null) {
      throw ValidationException.withMessages({
        'email': ['Invalid credentials.'],
      });
    }
    final token = await Auth.issueToken(user, 'cli', abilities: ['posts:read']);
    return {'token': token.plainTextToken, 'token_type': 'Bearer'};
  }
}
// #endregion auth-token

// #region auth-jwks
// ID tokens of Firebase Authentication (Google, email, ...).
final firebase = JwksVerifier.firebase('my-project');

// ID tokens of Google Sign-In, for one OAuth client.
final google = JwksVerifier.google('123.apps.googleusercontent.com');

// Any other provider: here the access tokens Auth0 issues for an API.
final auth0 = JwksVerifier(
  Uri.parse('https://tenant.eu.auth0.com/.well-known/jwks.json'),
  issuers: {'https://tenant.eu.auth0.com/'},
  audience: 'https://api.example.com',
  algorithms: {JwtAlgorithm.rs256},
);

Future<String?> firebaseUid(String idToken) async {
  try {
    return (await firebase.verify(idToken)).subject;
  } on JwtKeysUnavailableException {
    abort(503); // Google's keys could not be loaded: not the token's fault
  } on JwtException {
    return null; // refused
  }
}
// #endregion auth-jwks

// #region auth-jwt-controller
// lib/app/http/controllers/auth_controller.dart
final class AuthController {
  Future<Object?> register(Request request) async {
    final data = await request.validate({
      'name': Rules.required().string().max(255),
      'email': Rules.required().email().unique('users'),
      'password': Rules.required().string().min(8).confirmed(),
    });
    final user = await User.create({
      'name': data.string('name'),
      'email': data.string('email'),
      'password': await Hash.make(data.string('password')),
    });
    return Response.created(await _token(user));
  }

  Future<Object?> login(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    final user = await Auth.retrieveByCredentials<User>({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (user == null) {
      throw ValidationException.withMessages({
        'email': ['These credentials do not match our records.'],
      });
    }
    return _token(user);
  }

  Future<Object?> logout(Request request) async {
    await Auth.jwtGuard().invalidate(); // the token of this request
    return Response.noContent();
  }

  Future<Map<String, Object?>> _token(User user) async => {
    'token': await Auth.issueJwt(user),
    'token_type': 'Bearer',
  };
}
// #endregion auth-jwt-controller

// #region auth-jwt-routes
// routes/api.dart
void apiRoutes(Router router) {
  final auth = AuthController();

  router.post('/auth/register', auth.register).middleware([
    Mw.throttle('register'),
  ]);
  router.post('/auth/login', auth.login).middleware([Mw.throttle('login')]);
  router.post('/auth/logout', auth.logout).middleware([Mw.auth()]);
}
// #endregion auth-jwt-routes

// #region auth-policy
// lib/app/policies/post_policy.dart
final class PostPolicy extends Policy<Post> {
  const PostPolicy();

  @override
  bool create(Authenticatable? user) => user is User && user.isEditor;

  @override
  bool update(Authenticatable? user, Post post) =>
      user is User && user.id == post.userId;

  @override
  AuthResponse view(Authenticatable? user, Post post) =>
      user is User && user.id == post.userId
      ? const AuthResponse.allow()
      : const AuthResponse.denyAsNotFound(); // a 404 in place of the 403

  @override
  AuthResponse delete(Authenticatable? user, Post post) =>
      user is User && user.isEditor
      ? const AuthResponse.allow()
      : const AuthResponse.deny('Only an editor deletes a post.');
}
// #endregion auth-policy

// #region auth-gates
// bootstrap/policies.dart
void registerPolicies(AuthorizationGate gate) {
  gate.define('publish', (user, _) => user is User && user.isEditor);
  gate.policy<Post>(const PostPolicy());
}
// #endregion auth-gates

void defineFeatures() {
  // #region feature-define
  Feature.define(
    'new-scoring-engine',
    (scope) => scope is User && scope.email.endsWith('@company.com'),
  );

  // Rich values: any value but false is active.
  Feature.define('checkout', (scope) => scope == null ? 'classic' : 'v2');
  // #endregion feature-define
}

Future<(Object?, bool, bool)> checkFeatures(Team team) async {
  // #region feature-check
  if (await Feature.active('new-scoring-engine')) {
    // ...
  }
  final variant = await Feature.value('checkout'); // 'classic' or 'v2'
  final forTeam = await Feature.forScope(team).active('new-scoring-engine');
  final both = await Feature.allAreActive(['new-scoring-engine', 'checkout']);
  // #endregion feature-check
  return (variant, forTeam, both);
}

Future<void> changeFeatures(User user) async {
  // #region feature-change
  await Feature.activate('checkout', 'v3'); // for the current user
  await Feature.forScope(user).deactivate('new-scoring-engine');
  await Feature.forget('checkout'); // resolve again next time
  await Feature.activateForEveryone('new-scoring-engine');
  await Feature.deactivateForEveryone('new-scoring-engine');
  await Feature.purge(['checkout']); // or purge() for all
  // #endregion feature-change
}

final class ScoreController {
  Future<Object?> index(Request request) async => {'engine': 'v2'};
}

// #region http-client-request
Future<Object?> createCharge(String apiKey) async {
  final response = await Http.withToken(apiKey)
      .baseUrl('https://api.example.com')
      .timeout(10.seconds)
      .retry(3, delay: 200.milliseconds)
      .acceptJson()
      .post('/v1/charges', json: {'amount': 5000, 'currency': 'idr'});

  response.throwIfFailed(); // RequestException on 4xx/5xx
  return response.json('id'); // dot paths: response.json('data.0.id')
}
// #endregion http-client-request

// #region http-client-breaker
/// Every call to the gateway starts here, so that all share the settings.
PendingRequest gateway() => Http.baseUrl('https://api.example.com')
    .timeout(5.seconds)
    .breaker(
      service: 'payments',
      failures: 5,
      within: 1.minutes,
      coolDown: 30.seconds,
      maxConcurrent: 20,
    );

Future<Object?> chargeStatus(String id) async {
  try {
    final response = await gateway().get('/v1/charges/$id');
    return response.throwIfFailed().json('status');
  } on HttpBreakerException catch (error) {
    // Nothing was sent. Without this catch the client gets a 503.
    return {'status': 'unknown', 'retry_after': error.retryAfter.inSeconds};
  }
}
// #endregion http-client-breaker

Future<void> fakeCharges() async {
  // #region http-client-fake
  final http = Http.fake({
    'api.example.com/v1/*': Http.response({'id': 'ch_1'}, 201),
    'hooks.example.com/*': Http.sequence([
      Http.response({'error': 'busy'}, 503),
      Http.response({'ok': true}),
    ]),
    'slow.example.com/*': (ClientRequest request) => Http.response('ok'),
  });
  Http.preventStrayRequests(); // unstubbed URLs throw instead of answering 200

  await createCharge('sk_test'); // the code under test

  http.assertSent(
    (request) =>
        request.url.host == 'api.example.com' && request.json('amount') == 5000,
  );
  http.assertSentCount(1);
  http.assertNotSent((request) => request.method == 'DELETE');
  // #endregion http-client-fake
}

// #region broadcast-event
final class OrderShipped with ShouldBroadcast {
  OrderShipped(this.order);
  final Order order;

  @override
  List<String> broadcastOn() => [Channels.private('orders.${order.id}')];

  @override
  Map<String, Object?> broadcastWith() => {'id': order.id, 'status': 'shipped'};
}
// #endregion broadcast-event

Future<void> broadcastOrder(Order order) async {
  // #region broadcast-dispatch
  // The listeners, then the broadcast:
  await Event.dispatch(OrderShipped(order));
  // Laravel's broadcast($event)->toOthers():
  await Broadcast.event(OrderShipped(order).toOthers());
  // An event without a class:
  await Broadcast.send('price.updated', ['prices'], {'sku': 'A1', 'price': 12});
  // #endregion broadcast-dispatch
}

final class OrderController {
  Future<Object?> ship(Request request) async {
    final order = await Order.findOrFail(request.param<int>('order'));
    await Event.dispatch(OrderShipped(order));
    await Broadcast.send('price.updated', ['prices'], {'sku': 'A1'});
    return {'shipped': true};
  }
}

// #region broadcast-channels
// routes/channels.dart
void channelRoutes(ChannelRegistry channels) {
  channels.channel(
    'App.Models.User.{id}',
    (user, params) => '${user.authIdentifier}' == params['id'],
  );
  channels.channel('orders.{orderId}', (user, params) async {
    final {'orderId': orderId} = params;
    final order = await Order.find(int.parse(orderId));
    return order?.userId == user.authIdentifier;
  });
  channels.channel(
    'chat.{room}',
    (user, _) => user is User ? {'id': user.id, 'name': user.name} : false,
  );
}
// #endregion broadcast-channels

void describedChannels(ChannelRegistry channels) {
  // #region broadcast-describe
  channels.channel(
    'orders.{orderId}',
    (user, params) async {
      final {'orderId': orderId} = params;
      final order = await Order.find(int.parse(orderId));
      return order?.userId == user.authIdentifier;
    },
    type: 'private',
    events: [
      BroadcastEventSchema(
        'OrderShipped',
        data: JsonSchema.object({'id': JsonSchema.integer().required()}),
      ),
    ],
  );
  // #endregion broadcast-describe
}

void webRoutes(Router router) {
  final tokens = TokenController();
  final scores = ScoreController();
  final orders = OrderController();

  router.post('/tokens', tokens.store);
  // #region feature-route
  router.get('/api/v2/scores', scores.index).middleware([
    Mw.feature(['new-scoring-engine']),
  ]);
  // #endregion feature-route
  router.post('/orders/{order}/ship', orders.ship);
}

Application createApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': Encrypter.generateKey(),
          'DB_DATABASE': ':memory:',
          'BROADCAST_CONNECTION': 'daravel',
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [
          CreateTables(),
          CreatePersonalAccessTokensTable(),
        ])
        // #region auth-guards
        .withAuth((auth) {
          auth.token<User>('token', ModelUserProvider(User.definition));
          auth.jwt<User>('jwt', ModelUserProvider(User.definition));
        })
        // #endregion auth-guards
        .withPolicies(registerPolicies)
        .withBroadcasting(channels: channelRoutes)
        .withRouting(web: webRoutes)
        .create();

/// A project whose only guard is the JWT one (auth.md, "Register, login and
/// logout with JWT").
Application createJwtApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': Encrypter.generateKey(),
          'DB_DATABASE': ':memory:',
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateTables()])
        // #region auth-jwt-guard
        .withAuth((auth) {
          auth
            ..jwt<User>('jwt', ModelUserProvider(User.definition))
            ..shouldUse('jwt'); // the guard of Mw.auth() and Auth.user()
        })
        // #endregion auth-jwt-guard
        .withRateLimits((limiter) {
          for (final name in ['login', 'register']) {
            limiter.define(name, (request) => Limit.perMinute(5));
          }
        })
        .withRouting(
          api: (router) {
            apiRoutes(router);
            router
                .get('/me', (request) async => {'id': await Auth.id()})
                .middleware([Mw.auth()]);
          },
          apiPrefix: '/api',
        )
        .create();

void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    app = createApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });
  tearDown(() => app.shutdown());

  Future<User> user(String email, {bool editor = false}) => app.run(
    () async => User.create({
      'name': 'Ana',
      'email': email,
      'password': await Hash.make('secret'),
      'is_editor': editor,
    }),
  );

  test('the token login issues a token for valid credentials only', () async {
    await user('ana@example.com');

    final issued = await client.post(
      '/tokens',
      json: {'email': 'ana@example.com', 'password': 'secret'},
    );
    issued
      ..assertOk()
      ..assertJsonPath('token_type', 'Bearer');
    expect(issued.jsonMap['token'], contains('|'));
    final row = await app.run(() => DB.table('personal_access_tokens').first());
    expect(row?['name'], 'cli');
    expect(row?['abilities'], '["posts:read"]');

    (await client.post(
      '/tokens',
      json: {'email': 'ana@example.com', 'password': 'wrong'},
    )).assertUnprocessable().assertJsonValidationErrors(['email']);
    (await client.post(
      '/tokens',
      json: {'email': 'nobody@example.com', 'password': 'secret'},
    )).assertUnprocessable().assertJsonValidationErrors(['email']);
    (await client.post(
      '/tokens',
      json: {'email': 'not an email'},
    )).assertUnprocessable().assertJsonValidationErrors(['email', 'password']);
  });

  test('register, login and logout with JWT', () async {
    final jwt = createJwtApp();
    addTearDown(jwt.shutdown);
    await jwt.boot();
    await jwt.run(() => App.make<Migrator>().run());
    final client = TestClient(jwt);

    final registered =
        (await client.post(
              '/api/auth/register',
              json: {
                'name': 'Ana',
                'email': 'ana@example.com',
                'password': 'secret-123',
                'password_confirmation': 'secret-123',
              },
            )).assertCreated().jsonMap['token']!
            as String;
    expect(registered.split('.'), hasLength(3), reason: 'a JWT');
    (await client.withToken(registered).get('/api/me')).assertOk();

    (await client.post(
      '/api/auth/login',
      json: {'email': 'ana@example.com', 'password': 'wrong'},
    )).assertUnprocessable().assertJsonValidationErrors(['email']);
    final token =
        (await client.post(
              '/api/auth/login',
              json: {'email': 'ana@example.com', 'password': 'secret-123'},
            )).assertOk().jsonMap['token']!
            as String;

    (await client.withToken(token).post('/api/auth/logout')).assertNoContent();
    (await client.withToken(token).get('/api/me')).assertUnauthorized();
    // Only the token that logged out: the one from registering still works.
    (await client.withToken(registered).get('/api/me')).assertOk();
    (await client.get('/api/me')).assertUnauthorized();
  });

  test('the guards and the gates are registered', () async {
    final ana = await user('ana@example.com', editor: true);
    final bob = await user('bob@example.com');
    await app.run(() async {
      expect(Auth.tokenGuard('token'), isA<TokenGuard<User>>());
      expect(Auth.jwtGuard('jwt'), isA<JwtGuard<User>>());
      final post = await Post.create({'user_id': ana.id, 'title': 'Hello'});

      Auth.setUser(ana);
      expect(await Gate.allows('publish'), isTrue);
      expect(await Gate.allows('update', [post]), isTrue);
      Auth.setUser(bob);
      expect(await Gate.allows('publish'), isFalse);
      expect(await Gate.allows('update', [post]), isFalse);
      expect(await Gate.allows('restore', [post]), isFalse); // the default

      // What each call of the gate returns, and what `create` is asked with.
      Auth.setUser(ana);
      // #region auth-gate-calls
      final bool may = await Gate.allows('create', [Post]);
      final AuthResponse answer = await Gate.inspect('delete', [post]);
      await Gate.authorize('create', [Post]); // or a 403
      // #endregion auth-gate-calls
      expect(may, isTrue);
      expect(answer.allowed, isTrue);
      Auth.setUser(bob);
      expect(
        (await Gate.inspect('delete', [post])).message,
        'Only an editor deletes a post.',
      );
      expect(await Gate.allows('create', [Post]), isFalse);
      await expectLater(
        Gate.authorize('create', [Post]),
        throwsA(isA<AuthorizationException>()),
      );
      await expectLater(
        Gate.authorize('view', [post]),
        throwsA(
          isA<AuthorizationException>()
              .having((e) => e.status, 'status', 404)
              .having((e) => e.message, 'message', 'Not Found'),
        ),
      );
    });
  });

  test('one body for every 404 hides which rows there are', () async {
    final base = Directory.systemTemp.createTempSync('hidden_404');
    final ApplicationBuilder builder =
        Application.configure(basePath: base.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .withPolicies(registerPolicies)
            .withRouting(
              web: (router) {
                router.bindModel('post', Post.definition);
                router.get('/view/{post}', (_) => 'ok').middleware([
                  Mw.can('view', ['post']),
                ]);
              },
            );
    // #region auth-hidden-404
    // bootstrap/app.dart
    builder.withExceptions((exceptions) {
      exceptions.render<HttpException>(
        (error, request) => error.status == 404
            ? Response.json({'message': 'Not Found'}, status: 404)
            : null,
      );
    });
    // #endregion auth-hidden-404
    final app = builder.create();
    await app.boot();
    try {
      await app.run(() async {
        await Schema.create('posts', (t) {
          t.id();
          t.integer('user_id');
          t.string('title');
          t.timestamps();
        });
        await DB.table('posts').insert({'id': 7, 'user_id': 1, 'title': 'x'});
      });
      final client = TestClient(app);
      final bodies = <String>{};
      // Row 7 is there, 8 is not; one id is written in three ways.
      for (final id in ['7', '8', '007', '008', '+7', '+8', '%207', 'x']) {
        final answer = await client.get('/view/$id');
        expect(answer.status, 404, reason: id);
        bodies.add('${answer.headers['content-type']} ${answer.body}');
      }
      expect(bodies, hasLength(1));
      expect(bodies.single, isNot(contains('Post')));
    } finally {
      await app.shutdown();
      base.deleteSync(recursive: true);
    }
  });

  test('features resolve, are checked and changed', () async {
    final ana = await user('ana@company.com');
    final bob = await user('bob@example.com');
    await app.run(() async {
      defineFeatures();
      final team = Team()..setAttr('id', 1);

      Auth.setUser(ana);
      expect(await checkFeatures(team), ('v2', false, true));
      Auth.setUser(bob);
      expect(await checkFeatures(team), ('v2', false, false));
      Auth.forgetUser();
      expect(await Feature.value('checkout'), 'classic');

      Auth.setUser(ana);
      await changeFeatures(ana);
      expect(await Feature.forScope(ana).active('new-scoring-engine'), isFalse);
      expect(await Feature.value('checkout'), 'v2'); // purged: resolved again
    });
  });

  test('the feature middleware answers 400 without the feature', () async {
    final ana = await user('ana@company.com');
    final bob = await user('bob@example.com');
    await app.run(defineFeatures);
    (await client.actingAs(ana).get('/api/v2/scores')).assertOk();
    (await client.actingAs(bob).get('/api/v2/scores')).assertStatus(400);
  });

  test('http client: breaker', () async {
    await app.run(() async {
      var status = 503;
      final http = Http.fake({
        '*': (ClientRequest request) =>
            Http.response({'status': 'paid'}, status),
      });
      Clock.freeze();
      addTearDown(Clock.restore);
      for (var i = 0; i < 5; i++) {
        await expectLater(chargeStatus('1'), throwsA(isA<RequestException>()));
      }
      expect(await chargeStatus('1'), {'status': 'unknown', 'retry_after': 30});
      http.assertSentCount(5);
      travel(30.seconds);
      status = 200;
      expect(await chargeStatus('1'), 'paid');
    });
  });

  test('the HTTP client example sends and the fake records', () async {
    await app.run(() async {
      await fakeCharges();
      expect(await createCharge('sk_test'), 'ch_1');
      await expectLater(
        Http.get('https://elsewhere.example.org/'),
        throwsA(isA<StrayRequestException>()),
      );
    });
  });

  test('channels admit whom they say', () async {
    final ana = await user('ana@example.com');
    final bob = await user('bob@example.com');
    await app.run(() async {
      final order = await Order.create({'user_id': ana.id});
      final channels = app.broadcastChannels;
      Future<Object?> authorize(User user, String channel) =>
          channels.authorize(user, channel);

      expect(await authorize(ana, 'private-App.Models.User.${ana.id}'), isTrue);
      // A refusal is null, as for a channel no pattern matches.
      expect(await authorize(bob, 'private-App.Models.User.${ana.id}'), isNull);
      expect(await authorize(ana, 'private-orders.${order.id}'), isTrue);
      expect(await authorize(bob, 'private-orders.${order.id}'), isNull);
      expect(await authorize(ana, 'private-orders.99'), isNull);
      expect(await authorize(ana, 'presence-chat.1'), {
        'id': ana.id,
        'name': 'Ana',
      });
    });
  });

  test('a described channel lists its events', () async {
    final channels = ChannelRegistry();
    describedChannels(channels);
    final described = channels.describe().single;
    expect(described.type, 'private');
    expect(described.parameters, ['orderId']);
    expect(described.events.single.name, 'OrderShipped');
    final ana = await user('ana@example.com');
    final order = await app.run(() => Order.create({'user_id': ana.id}));
    await app.run(() async {
      expect(await channels.authorize(ana, 'private-orders.${order.id}'), true);
    });
  });

  test('an event is dispatched and broadcast', () async {
    final ana = await user('ana@example.com');
    await app.run(() async {
      final order = await Order.create({'user_id': ana.id});
      final broadcasts = Broadcast.fake();
      await broadcastOrder(order);
      broadcasts
        ..assertBroadcastedTimes<OrderShipped>(2)
        ..assertBroadcasted<OrderShipped>(channel: 'private-orders.${order.id}')
        ..assertSent('price.updated', channel: 'prices');
      expect(broadcasts.broadcasts.first.data, {
        'id': order.id,
        'status': 'shipped',
      });
    });
  });

  test('a shipped order is broadcast', () async {
    final ana = await user('ana@example.com');
    await app.run(
      () => DB.table('orders').insert({'id': 7, 'user_id': ana.id}),
    );
    // #region broadcast-fake
    final broadcasts = Broadcast.fake();
    await client.post('/orders/7/ship');
    broadcasts
      ..assertBroadcasted<OrderShipped>(channel: 'private-orders.7')
      ..assertBroadcasted<OrderShipped>(where: (e) => e.order.id == 7)
      ..assertBroadcastedTimes<OrderShipped>(1)
      ..assertSent('price.updated', channel: 'prices') // Broadcast.send(...)
      ..assertNothingBroadcastedTo('private-admin');
    Broadcast.restore();
    // #endregion broadcast-fake
  });
}
